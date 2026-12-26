import XCTest
@testable import GluonCore

private let password = "dummy-master-password-for-tests"
private let other = "another-dummy-password-entirely"

@MainActor private final class FakeClipboard: Clipboard {
    var text: String?
    func put(_ text: String, secret: Bool) { self.text = text }
    func clearOurs() { text = nil }
}

@MainActor private final class FakeSurroundings: Surroundings {
    var leave: @MainActor () -> Void = {}
    var screenLocked = false
    var idle = Duration.zero
    var now = ContinuousClock.now
    func onLeaving(_ act: @escaping @MainActor () -> Void) { leave = act }
}

/// Runs something right after one kind of call finished, before its result arrives.
private struct Interrupting: VaultTransport {
    let op: Op
    let act: @Sendable () -> Void
    func send(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8]) throws -> VaultReply {
        let reply = try LocalTransport().send(handle, op, request)
        if op == self.op.rawValue { act() }
        return reply
    }
}

/// Everything here uses the real vault on a temporary folder.
@MainActor final class AppModelTests: XCTestCase {
    private var root: URL!
    private let clipboard = FakeClipboard()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func model(_ transport: any VaultTransport = LocalTransport(), now: @escaping @MainActor () -> Date = { Date() }) -> AppModel {
        AppModel(folder: root.appending(path: "v", directoryHint: .notDirectory), clipboard: clipboard, transport: transport, now: now)
    }
    private func opened() async throws -> AppModel {
        let m = model()
        await m.start()
        XCTAssertEqual(m.phase, .new)
        try await m.create(password: password)
        XCTAssertEqual(m.phase, .open)
        return m
    }
    /// Where the vault in use is stored.
    private func place() throws -> URL {
        let current = try String(contentsOf: root.appending(path: "v/current"), encoding: .utf8)
        return root.appending(path: "v/vaults/\(current)")
    }
    private func login(_ title: String, secret: String = "dummy-secret") -> Patch {
        var d = Draft()
        (d.title, d.username, d.secret) = (title, "me", secret)
        return d.patch
    }
    private func assertThrows(_ expected: Failure, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("expected \(expected)", line: line)
        } catch { XCTAssertEqual(error as? Failure, expected, line: line) }
    }

    func testAnItemIsAddedFoundEditedCopiedAndDeleted() async throws {
        let m = try await opened()
        var d = Draft()
        (d.title, d.username, d.secret, d.oneTimeCode, d.notes) = ("Example", "me", "s3cret", "JBSWY3DPEHPK3PXP", "a note")
        d.addresses = [.init(Site(url: " https://example.test ")), .init()]
        d.fields = [.init(name: "PIN", hidden: true), .init()]
        d.fields[0].value = "1234"
        let request = UUID()
        try await m.add(.login, d.patch, request: request)
        try await m.add(.login, d.patch, request: request)
        try await m.add(.note, login("Other"), request: UUID())
        XCTAssertEqual(m.items.map(\.title), ["Example", "Other"])

        m.search = "exam me"
        XCTAssertEqual(m.shown.map(\.title), ["Example"])
        m.selection = m.shown[0].id
        let item = try XCTUnwrap(m.selected)
        XCTAssertEqual(item.sites, [Site(url: "https://example.test")])
        XCTAssertTrue(m.revealed.isEmpty)
        try await m.reveal(.field(0))
        XCTAssertEqual(m.revealed, [.field(0): "1234"])
        try await m.copy(.secret)
        XCTAssertEqual(clipboard.text, "s3cret")

        var edit = Draft(item, notes: try await m.notes(of: item))
        XCTAssertEqual(edit.patch, Patch(), "opening the editor changes nothing")
        edit.removesCode = true
        XCTAssertEqual(edit.patch.oneTimeCode, "")
        XCTAssertNil(edit.patch.secret)
        edit.removesCode = false
        edit.title = "Renamed"
        edit.fields.insert(.init(name: "new"), at: 0)
        edit.fields[0].value = "v"
        try await m.edit(item, edit.patch)
        XCTAssertTrue(m.revealed.isEmpty)
        try await m.reveal(.secret)
        try await m.reveal(.field(1))
        XCTAssertEqual(m.revealed, [.secret: "s3cret", .field(1): "1234"])
        await assertThrows(.revisionConflict) { try await m.edit(item, edit.patch) }

        try await m.delete(try XCTUnwrap(m.selected))
        XCTAssertEqual(m.items.map(\.title), ["Other"])
        XCTAssertNil(m.selection)
    }

    func testOneTimeCodesMatchThePublishedExample() async throws {
        let m = model(now: { Date(timeIntervalSince1970: 59) })
        await m.start()
        try await m.create(password: password)
        var d = Draft()
        (d.title, d.oneTimeCode) = ("t", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ") // RFC 6238
        try await m.add(.login, d.patch, request: UUID())
        try await m.copyCode()
        XCTAssertEqual(clipboard.text, "287082")
        XCTAssertEqual(m.code?.until, Date(timeIntervalSince1970: 60))
    }

    func testLockingForgetsEverything() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        try await m.reveal(.secret)
        try await m.copy(.secret)
        m.lock()
        XCTAssertEqual(m.phase, .locked)
        XCTAssertTrue(m.items.isEmpty && m.revealed.isEmpty && m.selection == nil && clipboard.text == nil)
        await assertThrows(.sessionExpired) { try await m.add(.login, login("late"), request: UUID()) }
        await assertThrows(.unlockFailed) { try await m.unlock(.password("wrong")) }
        XCTAssertEqual(m.phase, .locked)
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.map(\.title), ["Example"])
    }

    /// Locks when the vault has answered and the window has not heard it yet.
    private final class LockAfter: VaultTransport, @unchecked Sendable {
        var op: Op?
        weak var model: AppModel?
        private var asked: (UInt64, [UInt8])?
        func send(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8]) throws -> VaultReply {
            let copy = request
            let reply = try LocalTransport().send(handle, op, copy)
            if op == Op.list.rawValue { asked = (handle, copy) }
            if op == self.op?.rawValue { DispatchQueue.main.sync { MainActor.assumeIsolated { model?.lock() } } }
            return reply
        }
        /// Asks for the list again, exactly as the window last did.
        func stillOpen() -> Bool {
            guard let (handle, request) = asked else { return false }
            return (try? LocalTransport().send(handle, Op.list.rawValue, request)) != nil
        }
    }

    /// Whatever the vault was doing, a lock wins, and the vault itself is closed too.
    func testALockWinsOverEveryLateResult() async throws {
        let t = LockAfter(), m = model(t)
        t.model = m
        await m.start()
        try await m.create(password: password)
        try await m.add(.login, login("Example"), request: UUID())
        XCTAssertTrue(t.stillOpen())
        for op in [Op.unlock, .list, .state] {
            t.op = nil
            m.lock()
            t.op = op
            await assertThrows(.sessionExpired) { try await m.unlock(.password(password)) }
            XCTAssertEqual(m.phase, .locked, "\(op)")
            XCTAssertTrue(m.items.isEmpty)
            XCTAssertNil(m.unlockedAt)
            XCTAssertFalse(t.stillOpen(), "\(op)")
        }
        for copying in [false, true] {
            t.op = nil
            try await m.unlock(.password(password))
            m.selection = m.items[0].id
            t.op = .reveal
            await assertThrows(.sessionExpired) { copying ? try await m.copy(.secret) : try await m.reveal(.secret) }
            XCTAssertTrue(m.revealed.isEmpty)
            XCTAssertNil(clipboard.text)
            XCTAssertEqual(m.phase, .locked)
        }
    }

    /// The vault opened, but its list could not be read: the window stays shut, so the vault must too.
    func testAnUnlockThatFailsHalfwayClosesTheVault() async throws {
        final class NoList: VaultTransport, @unchecked Sendable {
            var fails = false
            var asked: (UInt64, [UInt8])?
            func send(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8]) throws -> VaultReply {
                let copy = request
                if op == Op.list.rawValue {
                    asked = (handle, copy)
                    if fails { throw Failure.integrityFailure }
                }
                return try LocalTransport().send(handle, op, copy)
            }
        }
        let t = NoList(), m = model(t)
        await m.start()
        try await m.create(password: password)
        m.lock()
        t.fails = true
        await assertThrows(.integrityFailure) { try await m.unlock(.password(password)) }
        let (handle, request) = try XCTUnwrap(t.asked)
        XCTAssertThrowsError(try LocalTransport().send(handle, Op.list.rawValue, request))
    }

    func testALockWhileAVaultIsMadeLeavesItLocked() async throws {
        let t = LockAfter(), m = model(t)
        (t.model, t.op) = (m, .create)
        await m.start()
        await assertThrows(.sessionExpired) { try await m.create(password: password) }
        XCTAssertEqual(m.phase, .locked)
        try await m.unlock(.password(password))
    }

    func testEveryReasonToLockLocks() async throws {
        let m = try await opened()
        let around = FakeSurroundings()
        let auto = AutoLock(m, around)
        auto.check()
        XCTAssertEqual(m.phase, .open)
        let reasons: [@MainActor () -> Void] = [
            { around.leave() },
            { around.screenLocked = true },
            { around.idle = AutoLock.idleLimit },
            { around.now = .now + AutoLock.openLimit },
        ]
        for reason in reasons {
            (around.screenLocked, around.idle, around.now) = (false, .zero, .now)
            if m.phase == .locked { try await m.unlock(.password(password)) }
            reason()
            auto.check()
            XCTAssertEqual(m.phase, .locked)
        }
    }

    func testRecoveryBackupRestoreAndRotation() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        let code = try await m.prepareRecovery(.password(password))
        await assertThrows(.codeMistyped) { try await m.confirmRecovery(typed: code + "A") }
        try await m.confirmRecovery(typed: code)
        let file = root.appending(path: "backup")
        let report = try await m.backup(to: file, .password(password))
        XCTAssertEqual(report, Report(items: 1, freshness: .matchesKnown))

        let new = try await m.prepareRotation(.recoveryCode(code))
        await assertThrows(.weakPassword) { try await m.rotate(typed: new, newPassword: "password1234") }
        XCTAssertEqual(m.phase, .open, "a refused password can be corrected")
        try await m.rotate(typed: new, newPassword: other)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNotNil(m.notice)
        await assertThrows(.unlockFailed) { try await m.unlock(.password(password)) }
        try await m.unlock(.recoveryCode(new))
        XCTAssertEqual(m.items.map(\.title), ["Example"])

        try FileManager.default.removeItem(at: root.appending(path: "v"))
        let fresh = model()
        await fresh.start()
        await assertThrows(.weakPassword) { try await fresh.restore(file, .recoveryCode(code), newPassword: "short") }
        try await fresh.restore(file, .recoveryCode(code), newPassword: other)
        XCTAssertEqual(fresh.items.map(\.title), ["Example"])
        XCTAssertEqual(fresh.origin, .unknown)
    }

    /// Replacing keys goes on in the vault, so the owner must hear that the password has changed.
    func testALockDuringARotationStillTellsTheResult() async throws {
        final class Box: @unchecked Sendable { weak var model: AppModel? }
        let box = Box()
        let m = model(Interrupting(op: .rotate) { DispatchQueue.main.sync { MainActor.assumeIsolated { box.model?.lock() } } })
        box.model = m
        await m.start()
        try await m.create(password: password)
        let code = try await m.prepareRotation(.password(password))
        try await m.rotate(typed: code, newPassword: other)
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("鍵を入れ替えました"))
        m.notice = nil
        try await m.unlock(.password(other))

        let again = try await m.prepareRotation(.password(other))
        await assertThrows(.passwordReused) { try await m.rotate(typed: again, newPassword: other) }
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("今までのパスワードで開いて"))
        try await m.unlock(.password(other))
    }

    /// Saved is saved, also when the independent note could not be written.
    func testAFailedNoteIsShownButNotCalledAFailure() async throws {
        let m = try await opened()
        let note = try place().appending(path: "checkpoint.new").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: note, withIntermediateDirectories: false)
        try await m.add(.login, login("Example"), request: UUID())
        XCTAssertEqual(m.status, .unconfirmed)
        XCTAssertEqual(m.items.map(\.title), ["Example"])
        await assertThrows(.anchorPending) { try await m.add(.login, login("Second"), request: UUID()) }
        try FileManager.default.removeItem(atPath: note)
        m.lock()
        try await m.unlock(.password(password))
        XCTAssertEqual(m.status, .normal)
    }

    func testAMissingNoteIsNotAFirstStart() async throws {
        let first = try await opened()
        first.lock()
        try FileManager.default.removeItem(at: try place().appending(path: "checkpoint"))
        let m = model()
        await m.start()
        XCTAssertEqual(m.phase, .needsRescue)
        await assertThrows(.alreadyExists) { try await m.create(password: password) }
    }

    func testARefusedVaultIsRescuedIntoANewOne() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        let old = try place()
        m.lock()
        try FileManager.default.removeItem(at: old.appending(path: "checkpoint"))
        await assertThrows(.anchorMissing) { try await m.unlock(.password(password)) }
        XCTAssertEqual(m.refused, .anchorMissing)
        let all = try await m.rescuable()
        XCTAssertEqual(all.map(\.inUse), [true])
        await assertThrows(.unlockFailed) { _ = try await m.examine(all[0], .password(other)) }
        let found = try await m.examine(all[0], .password(password))
        XCTAssertEqual(found, Found(items: 1, lost: 0, changes: 1))
        try await m.rescue(all[0], .password(password), newPassword: other)
        XCTAssertEqual(m.phase, .open)
        XCTAssertNil(m.refused)
        XCTAssertEqual(m.items.map(\.title), ["Example"])
        XCTAssertEqual(m.origin, .unknown)
        XCTAssertNotEqual(try place(), old)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.appending(path: "vault.db").path(percentEncoded: false)))
    }

    func testARescueLeftUnattendedIsForgotten() async throws {
        let m = try await opened()
        m.lock()
        try FileManager.default.removeItem(at: try place().appending(path: "checkpoint"))
        let around = FakeSurroundings()
        let auto = AutoLock(m, around)
        await m.start()
        XCTAssertEqual(m.phase, .needsRescue)
        let vault = try await m.rescuable()[0]
        _ = try await m.examine(vault, .password(password))
        let before = m.locks
        auto.check()
        XCTAssertEqual(m.locks, before)
        around.idle = AutoLock.idleLimit
        auto.check()
        XCTAssertNotEqual(m.locks, before, "the view and what was typed in it are replaced")
        await assertThrows(.notFound) { try await m.rescue(vault, .password(password), newPassword: other) }
        _ = try await m.examine(vault, .password(password))
        try await m.rescue(vault, .password(password), newPassword: other)
        XCTAssertEqual(m.phase, .open)
        XCTAssertFalse(m.examined)
    }

    func testDamagedFilesLeadToTheWaysOutNotToADeadEnd() async throws {
        let m = try await opened()
        m.lock()
        try Data().write(to: root.appending(path: "v/current"))
        async let first: Void = m.start()
        async let second: Void = m.start() // pressed twice
        _ = await (first, second)
        XCTAssertEqual(m.phase, .needsRescue)
        try await m.create(password: other, startingOver: true)
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(m.items, [])
    }

    func testAForgottenPasswordStillAllowsARestore() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        let file = root.appending(path: "backup")
        _ = try await m.backup(to: file, .password(password))
        m.lock()
        await assertThrows(.alreadyExists) { try await m.restore(file, .password(password), newPassword: other) }
        try await m.restore(file, .password(password), newPassword: other, settingAside: true)
        XCTAssertEqual(m.items.map(\.title), ["Example"])
    }

    func testSuggestedPasswordsAreAccepted() async throws {
        let m = model()
        await m.start()
        let words = try await m.suggestPassword()
        let (good, bad) = (try await m.isStrong(words), try await m.isStrong("password1234"))
        XCTAssertTrue(good && !bad)
        XCTAssertNotEqual(randomPassword(), randomPassword())
    }
}

@MainActor final class ClipboardTests: XCTestCase {
    func testOnlyOurOwnTextIsCleared() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let c = SystemClipboard(board, keep: .milliseconds(50))
        c.put("dummy", secret: true)
        XCTAssertEqual(board.string(forType: .string), "dummy")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(board.string(forType: .string))
        c.put("dummy", secret: true)
        board.clearContents()
        board.setString("theirs", forType: .string)
        c.clearOurs()
        XCTAssertEqual(board.string(forType: .string), "theirs")
    }
}
