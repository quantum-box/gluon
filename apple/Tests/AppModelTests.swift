import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// Runs something right after one kind of call finished, before its result arrives.
private struct Interrupting: VaultTransport {
    let inner: any VaultTransport
    let op: Op
    let act: @Sendable () -> Void
    func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
        let reply = try inner.send(op, request, file)
        if op == self.op.rawValue { act() }
        return reply
    }
    func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) { inner.onNews(act) }
}

/// Everything here uses the real vault on a temporary folder, through a real XPC connection.
@MainActor final class AppModelTests: RigCase {
    private func model(time: @escaping @Sendable () -> Date = { Date() }) -> AppModel {
        AppModel(newRig(time: time).transport(), now: time)
    }
    /// Where the vault in use is stored.
    private func place() throws -> URL {
        let current = try String(contentsOf: root.appending(path: "vault/current"), encoding: .utf8)
        return root.appending(path: "vault/vaults/\(current)")
    }
    func testALoginWithAPasswordButNoUserNameIsPointedOut() async throws {
        let m = try await opened()
        var d = Draft()
        d.title = "Example"
        XCTAssertFalse(d.lacksUsername, "nothing is there yet")
        d.secret = "dummy"
        XCTAssertTrue(d.lacksUsername)
        XCTAssertTrue(d.isComplete, "some sites have no user name")
        try await m.add(.login, d.patch, request: UUID())
        var saved = Draft(try XCTUnwrap(m.items.first))
        XCTAssertTrue(saved.lacksUsername, "also when it is opened again")
        saved.username = "me"
        XCTAssertFalse(saved.lacksUsername)
        d.kind = .token
        XCTAssertFalse(d.lacksUsername)
    }

    func testACardAndAnAddressHaveAPlaceForEachOfTheirParts() async throws {
        let m = try await opened()
        var d = Draft()
        d.title = "Visa"
        let login = d
        d.kind = .card
        XCTAssertEqual(d.fields.compactMap(\.part?.label), ["有効期限", "セキュリティコード"])
        XCTAssertNil(d.patch.fields, "an empty place is nothing")
        d.fields[1].value = "123"
        try await m.add(.card, d.patch, request: UUID())
        let card = try XCTUnwrap(m.items.first)
        XCTAssertEqual(card.kind, .card)
        XCTAssertEqual(card.name(of: .field(0)), "セキュリティコード")
        var saved = Draft(card)
        XCTAssertEqual(saved.fields.map(\.name), ["cc-exp", "cc-csc"])
        XCTAssertEqual(saved.patch, Patch())
        saved.remove(saved.fields[1].id)
        XCTAssertEqual(saved.patch.fields, [])
        XCTAssertEqual(saved.fields.map(\.name), ["cc-exp", "cc-csc"], "the place stays")

        d.kind = .address
        XCTAssertEqual(d.fields.last?.name, "セキュリティコード", "what was typed stays, under the name that the owner read")
        d.fields.removeLast()
        d.kind = .login
        XCTAssertEqual(d, login)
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
        XCTAssertEqual(rig.clipboard.text, "s3cret")

        var edit = Draft(item)
        XCTAssertTrue(edit.notesAreHidden)
        XCTAssertEqual(edit.patch, Patch(), "opening the editor changes nothing")
        edit.show(notes: try await m.notes(of: item))
        XCTAssertEqual(edit.notes, "a note")
        XCTAssertEqual(edit.patch, Patch())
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
        let m = model(time: { Date(timeIntervalSince1970: 59) })
        await m.start()
        try await m.create(password: password)
        var d = Draft()
        (d.title, d.oneTimeCode) = ("t", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ") // RFC 6238
        try await m.add(.login, d.patch, request: UUID())
        try await m.copyCode()
        XCTAssertEqual(rig.clipboard.text, "287082")
        XCTAssertNil(m.code, "copying does not show it")
        try await m.revealCode()
        XCTAssertEqual(m.code?.text, "287082")
        XCTAssertEqual(m.code?.until, Date(timeIntervalSince1970: 60))
    }

    func testLockingForgetsEverything() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        try await m.reveal(.secret)
        try await m.copy(.secret)
        m.lock()
        XCTAssertEqual(m.phase, .locked)
        XCTAssertTrue(m.items.isEmpty && m.revealed.isEmpty && m.selection == nil)
        await eventually { self.rig.clipboard.text == nil }
        await assertThrows(.sessionExpired) { try await m.add(.login, login("late"), request: UUID()) }
        await assertThrows(.unlockFailed) { try await m.unlock(.password("wrong")) }
        XCTAssertEqual(m.phase, .locked)
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.map(\.title), ["Example"])
    }

    /// Locks when the vault has answered and the window has not heard it yet.
    private final class LockAfter: VaultTransport, @unchecked Sendable {
        var op: UInt32?
        weak var model: AppModel?
        private let inner: any VaultTransport
        private var asked: [UInt8]?
        init(_ inner: any VaultTransport) { self.inner = inner }
        func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
            let copy = request
            let reply = try inner.send(op, copy, file)
            if op == Op.list.rawValue { asked = copy }
            if op == self.op { DispatchQueue.main.sync { MainActor.assumeIsolated { model?.lock() } } }
            return reply
        }
        func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) { inner.onNews(act) }
        /// Asks for the list again, exactly as the window last did.
        func stillOpen() async -> Bool {
            guard let asked else { return false }
            return (try? await background { [inner] in try inner.send(Op.list.rawValue, asked, nil) }) != nil
        }
    }

    /// Whatever the vault was doing, a lock wins, and the vault itself is closed too.
    func testALockWinsOverEveryLateResult() async throws {
        let t = LockAfter(newRig().transport()), m = AppModel(t)
        t.model = m
        await m.start()
        try await m.create(password: password)
        try await m.add(.login, login("Example"), request: UUID())
        let before = await t.stillOpen()
        XCTAssertTrue(before)
        for op in [Op.unlock, .list, .state] {
            t.op = nil
            m.lock()
            t.op = op.rawValue
            await assertThrows(.sessionExpired) { try await m.unlock(.password(password)) }
            XCTAssertEqual(m.phase, .locked, "\(op)")
            XCTAssertTrue(m.items.isEmpty)
            let after = await t.stillOpen()
            XCTAssertFalse(after, "\(op)")
        }
        for copying in [false, true] {
            t.op = nil
            try await m.unlock(.password(password))
            m.selection = m.items[0].id
            t.op = copying ? AgentOp.copy.rawValue : Op.reveal.rawValue
            await assertThrows(.sessionExpired) { copying ? try await m.copy(.secret) : try await m.reveal(.secret) }
            XCTAssertTrue(m.revealed.isEmpty)
            await eventually { self.rig.clipboard.text == nil }
            XCTAssertEqual(m.phase, .locked)
        }
    }

    /// The vault opened, but its list could not be read: the window stays shut, so the vault must too.
    func testAnUnlockThatFailsHalfwayClosesTheVault() async throws {
        let m = try await opened()
        m.lock()
        rig.engine.failing.withLock { $0[.list] = .integrityFailure }
        await assertThrows(.integrityFailure) { try await m.unlock(.password(password)) }
        XCTAssertEqual(m.phase, .locked)
        rig.engine.failing.withLock { $0 = [:] }
        // The window's next look finds it locked, not open.
        await m.start()
        XCTAssertEqual(m.phase, .locked)
    }

    func testALockWhileAVaultIsMadeLeavesItLocked() async throws {
        let t = LockAfter(newRig().transport()), m = AppModel(t)
        (t.model, t.op) = (m, Op.create.rawValue)
        await m.start()
        await assertThrows(.sessionExpired) { try await m.create(password: password) }
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNil(m.job)
        try await m.unlock(.password(password))
    }

    func testEveryReasonToLockLocks() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        rig.agent.check()
        XCTAssertEqual(m.phase, .open)
        let rig = rig!
        let reasons: [@MainActor () -> Void] = [
            { rig.around.leave() },
            { rig.around.screenLocked = true },
            { rig.around.screenLocked = nil },
            { rig.around.idle = Agent.idleLimit },
            { rig.around.idle = nil },
            { rig.clock.advance(.seconds(61)) }, // a sleep nobody told us about
            { for _ in 0..<(8 * 60) { rig.clock.advance(.seconds(60)); rig.agent.check() } },
        ]
        for (i, reason) in reasons.enumerated() {
            (rig.around.screenLocked, rig.around.idle) = (false, .zero)
            if m.phase != .open { try await m.unlock(.password(password)) }
            m.selection = m.items[0].id
            try await m.copy(.secret)
            reason()
            rig.agent.check()
            XCTAssertNil(rig.clipboard.text, "\(i)")
            // The window is told, and forgets what it showed.
            await eventually { m.phase == .locked && m.items.isEmpty }
        }
    }

    func testNothingOpensWhileTheMacCannotBeWatched() async throws {
        let m = try await opened()
        m.lock()
        rig.around.screenLocked = nil
        await assertThrows(.cannotWatch) { try await m.unlock(.password(password)) }
        (rig.around.screenLocked, rig.around.idle) = (false, nil)
        await assertThrows(.cannotWatch) { try await m.unlock(.password(password)) }
        rig.around.idle = .zero
        try await m.unlock(.password(password))
    }

    /// Quitting the app leaves the agent open, and the next window shows it without a password.
    func testANewWindowShowsAVaultThatIsStillOpen() async throws {
        var m: AppModel? = try await opened()
        try await m?.add(.login, login("Example"), request: UUID())
        m = nil
        let next = AppModel(rig.transport())
        await next.start()
        XCTAssertEqual(next.phase, .open)
        XCTAssertEqual(next.items.map(\.title), ["Example"])
        next.lock()
        await next.start()
        XCTAssertEqual(next.phase, .locked)
    }

    func testRecoveryBackupRestoreAndRotation() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        let code = try await m.prepareRecovery(.password(password))
        await assertThrows(.codeMistyped) { try await m.confirmRecovery(kept: code + "A") }
        try await m.confirmRecovery(kept: code)
        let file = root.appending(path: "backup")
        let report = try await m.backup(to: file, .password(password))
        XCTAssertEqual(report, Report(items: 1, freshness: .matchesKnown))

        let new = try await m.prepareRotation(.recoveryCode(code))
        await assertThrows(.weakPassword) { try await m.rotate(kept: new, newPassword: "password1234") }
        XCTAssertEqual(m.phase, .open, "a refused password can be corrected")
        try await m.rotate(kept: new, newPassword: other)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNotNil(m.notice)
        await assertThrows(.unlockFailed) { try await m.unlock(.password(password)) }
        try await m.unlock(.recoveryCode(new))
        XCTAssertEqual(m.items.map(\.title), ["Example"])

        try FileManager.default.removeItem(at: root.appending(path: "vault"))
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
        let m = AppModel(Interrupting(inner: newRig().transport(), op: .rotate) { DispatchQueue.main.sync { MainActor.assumeIsolated { box.model?.lock() } } })
        box.model = m
        await m.start()
        try await m.create(password: password)
        let code = try await m.prepareRotation(.password(password))
        try await m.rotate(kept: code, newPassword: other)
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("鍵を入れ替えました"))
        m.notice = nil
        try await m.unlock(.password(other))

        let again = try await m.prepareRotation(.password(other))
        await assertThrows(.passwordReused) { try await m.rotate(kept: again, newPassword: other) }
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("今までのパスワードと復旧コードが使えます"))
        try await m.unlock(.password(other))
    }

    /// Saved is saved, also when the independent note could not be written.
    func testAFailedNoteIsShownButNotCalledAFailure() async throws {
        let m = try await opened()
        let note = try place().appending(path: "checkpoint.note-kept-in-a-file").path(percentEncoded: false)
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

    /// The banner speaks of now, not of when the vault was opened.
    func testANewWindowShowsTheStatusOfNow() async throws {
        let m = try await opened()
        let note = try place().appending(path: "checkpoint.note-kept-in-a-file").path(percentEncoded: false)
        try FileManager.default.createDirectory(atPath: note, withIntermediateDirectories: false)
        try await m.add(.login, login("Example"), request: UUID())
        let next = AppModel(rig.transport())
        await next.start()
        XCTAssertEqual(next.status, .unconfirmed)
        try FileManager.default.removeItem(atPath: note)
        try await next.add(.login, login("Second"), request: UUID())
        XCTAssertEqual(next.status, .normal, "saved and confirmed again")
    }

    private func onMain(_ op: Op, _ act: @escaping @MainActor @Sendable () -> Void) {
        rig.engine.after.withLock { $0 = { if $0 == op { DispatchQueue.main.sync { MainActor.assumeIsolated(act) } } } }
    }
    private func says(_ m: AppModel, _ words: String, line: UInt = #line) {
        XCTAssertTrue(m.notice?.contains(words) ?? false, m.notice ?? "nothing", line: line)
        m.notice = nil
    }

    /// Whoever hears no answer must still learn which password and which paper count.
    func testTheEndOfAChangeOfKeysIsAlwaysTold() async throws {
        let m = try await opened()
        let rig = rig!
        var code = try await m.prepareRotation(.password(password))
        onMain(.rotate) { rig.dropConnections() }
        await assertThrows(.unreachable) { try await m.rotate(kept: code, newPassword: other) }
        says(m, "確認できません")
        rig.engine.after.withLock { $0 = nil }
        await eventually { if case .unavailable = m.phase { true } else { false } }
        await m.start()
        XCTAssertEqual(m.phase, .locked)
        says(m, "鍵を入れ替えました")
        // The same for a window that comes later, until the vault has opened.
        let next = AppModel(rig.transport())
        await next.start()
        says(next, "鍵を入れ替えました")
        try await next.unlock(.password(other))
        await next.start()
        XCTAssertNil(next.notice)

        code = try await next.prepareRecovery(.password(other))
        onMain(.confirmRecovery) { rig.agent.lock() }
        try await next.confirmRecovery(kept: code)
        XCTAssertEqual(next.phase, .locked)
        says(next, "新しい復旧コードを登録しました")
        rig.engine.after.withLock { $0 = nil }
        try await next.unlock(.recoveryCode(code))

        code = try await next.prepareRecovery(.password(other))
        onMain(.confirmRecovery) { rig.dropConnections() }
        await assertThrows(.unreachable) { try await next.confirmRecovery(kept: code) }
        says(next, "捨てないでください")
    }

    /// The window is back before the agent has finished with it.
    func testAWindowThatComesBackEarlyWaitsForTheEndOfAChangeOfKeys() async throws {
        let m = try await opened(), rig = rig!
        let code = try await m.prepareRotation(.password(password))
        let hold = Hold(rig, .state)
        onMain(.rotate) { rig.dropConnections() }
        await assertThrows(.unreachable) { try await m.rotate(kept: code, newPassword: other) }
        await fulfillment(of: [hold.reached], timeout: 10)
        let next = AppModel(rig.transport())
        let starting = Task { await next.start() }
        try await Task.sleep(for: .milliseconds(200))
        hold.release()
        await starting.value
        XCTAssertEqual(next.phase, .locked)
        says(next, "鍵を入れ替えました")
    }

    /// The keychain did not answer when the new vault was already in use.
    func testAnUnclearEndOfANewVaultIsLookedUpAndTold() async throws {
        let m = model()
        await m.start()
        rig.engine.lying.withLock { $0 = [.create: .checkpointUnavailable, .restore: .checkpointUnavailable] }
        await assertThrows(.checkpointUnavailable) { try await m.create(password: password) }
        XCTAssertEqual(m.phase, .locked)
        says(m, "確認できません")
        try await m.unlock(.password(password))
        let file = root.appending(path: "backup")
        _ = try await m.backup(to: file, .password(password))
        m.lock()
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        let looks = rig.engine.count(.open)
        await assertThrows(.checkpointUnavailable) { try await m.restore(file, .password(password), newPassword: other, settingAside: true) }
        XCTAssertEqual(rig.engine.count(.open), looks + 1, "the agent opens the folder afresh")
        XCTAssertFalse(m.touchID)
        XCTAssertEqual(m.phase, .locked)
        says(m, "新しい保管庫に替わったか確認できません")
        try await m.unlock(.password(other))
    }

    func testABackupHasItsNameOnlyWhenItIsWhole() async throws {
        let m = try await opened()
        let folder = root.appending(path: "backups"), file = folder.appending(path: "b.gluonbackup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
        let seen = Mutex<[String]>([])
        rig.engine.after.withLock {
            $0 = { op in if op == .backup { seen.withLock { $0 = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] } } }
        }
        rig.engine.lying.withLock { $0[.backup] = .storage }
        await assertThrows(.storage) { _ = try await m.backup(to: file, .password(password)) }
        XCTAssertTrue(seen.withLock { $0.count == 1 && $0[0].hasPrefix("b.gluonbackup.") && $0[0].hasSuffix(".partial") })
        XCTAssertEqual(try names(), [])
        rig.engine.lying.withLock { $0 = [:] }
        // Somebody else takes the name in the meantime.
        rig.engine.after.withLock { $0 = { if $0 == .backup { try? Data("theirs".utf8).write(to: file) } } }
        for _ in 0..<2 { await assertThrows(.alreadyExists) { _ = try await m.backup(to: file, .password(password)) } }
        XCTAssertEqual(try Data(contentsOf: file), Data("theirs".utf8))
        XCTAssertEqual(try names(), ["b.gluonbackup"])
        rig.engine.after.withLock { $0 = nil }
        try FileManager.default.removeItem(at: file)
        _ = try await m.backup(to: file, .password(password))
        XCTAssertEqual(try names(), ["b.gluonbackup"])
        let report = try await m.verifyBackup(file, .password(password))
        XCTAssertEqual(report.items, 0)
    }

    func testAMissingNoteIsNotAFirstStart() async throws {
        try await opened().lock()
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
        try await opened().lock()
        try FileManager.default.removeItem(at: try place().appending(path: "checkpoint"))
        let m = model()
        await m.start()
        XCTAssertEqual(m.phase, .needsRescue)
        let vault = try await m.rescuable()[0]
        _ = try await m.examine(vault, .password(password))
        let before = m.locks
        rig.agent.check()
        XCTAssertEqual(m.locks, before)
        rig.around.idle = Agent.idleLimit
        rig.agent.check()
        await eventually { m.locks != before } // the view and what was typed in it are replaced
        await assertThrows(.notFound) { try await m.rescue(vault, .password(password), newPassword: other) }
        rig.around.idle = .zero
        _ = try await m.examine(vault, .password(password))
        try await m.rescue(vault, .password(password), newPassword: other)
        XCTAssertEqual(m.phase, .open)
        XCTAssertFalse(m.examined)
    }

    func testDamagedFilesLeadToTheWaysOutNotToADeadEnd() async throws {
        try await opened().lock()
        try Data().write(to: root.appending(path: "vault/current"))
        let m = model()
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
        let words = try await m.suggestWords().joined(separator: "-")
        let (good, bad) = (try await m.strength(words), try await m.strength("password1234"))
        XCTAssertTrue(good.isEnough && !bad.isEnough)
        XCTAssertGreaterThan(good.score, bad.score)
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

    /// Clipboard histories look again and again, and skip only what is marked when they look.
    func testTheTextIsNeverThereWithoutItsMark() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let name = board.name, over = Atomic(false), marked = Atomic(0), bare = Atomic(0)
        let done = expectation(description: "stopped looking")
        Thread.detachNewThread {
            let board = NSPasteboard(name: name)
            while !over.load(ordering: .relaxed) {
                guard let types = board.types, types.contains(.string) else { continue }
                if types.contains(.init("org.nspasteboard.ConcealedType")) { marked.add(1, ordering: .relaxed) } else { bare.add(1, ordering: .relaxed) }
            }
            done.fulfill()
        }
        let c = SystemClipboard(board)
        for _ in 0..<300 { c.put("dummy", secret: true) }
        over.store(true, ordering: .relaxed)
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(bare.load(ordering: .relaxed), 0)
        XCTAssertGreaterThan(marked.load(ordering: .relaxed), 0)
    }
}
