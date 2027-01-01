import CryptoKit
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// What a client gets when it does not use our app but writes its own messages.
@MainActor final class AgentTests: RigCase {
    private func ask(_ t: any VaultTransport, _ op: UInt32, _ values: [Value] = [], _ file: FileHandle? = nil) async throws -> Value {
        try await background {
            var bytes = [UInt8]()
            Value.list(values).write(to: &bytes)
            return try t.send(op, bytes, file).value
        }
    }
    private func ask(_ t: any VaultTransport, _ op: Op, _ values: [Value] = [], _ file: FileHandle? = nil) async throws -> Value {
        try await ask(t, op.rawValue, values, file)
    }
    /// A vault with one item, and a second window that writes its own messages.
    private struct Open {
        let model: AppModel
        let raw: XPCTransport
        let item: Item
        let session: Value
    }
    private func ready(promptLimit: Duration = .seconds(30)) async throws -> Open {
        let m = try await opened(promptLimit: promptLimit)
        try await m.add(.login, login("Example", site: "https://example.test"), request: UUID())
        let raw = rig.transport()
        let look = try await background { try VaultClient(raw).look(again: false) }
        return Open(model: m, raw: raw, item: m.items[0], session: .number(try XCTUnwrap(look.open).number))
    }
    private func message(_ values: Value...) -> Data {
        var bytes = [UInt8]()
        Value.list(values).write(to: &bytes)
        return Data(bytes)
    }
    private func patch(_ change: (inout Patch) -> Void) -> Value {
        var p = Patch()
        change(&p)
        return p.value
    }

    func testOnlyListedOperationsPassAndNoneThatTheAgentKeepsForItself() async throws {
        let o = try await ready()
        rig.engine.ops.withLock { $0 = [] }
        let secret = Value.bytes(Data(count: 32))
        let forbidden: [(UInt32, [Value])] = [
            (Op.open.rawValue, [.text(root.path), .text("")]), (Op.close.rawValue, []), (Op.unlockEnrolling.rawValue, [.text(password)]),
            (Op.unlockDevice.rawValue, [secret]), (Op.forgetDevice.rawValue, []), (0, []), (31, []), (1000, []), (.max, []),
            (40, []), (1006, []), (32, [.number(1), .text("https://a.test")]), (33, []), (34, []), (2001, []), (2002, []),
        ]
        for (op, values) in forbidden { await assertThrows(.notAllowed, "\(op)") { _ = try await ask(o.raw, op, values) } }
        XCTAssertEqual(rig.engine.ops.withLock { $0 }, [])
        XCTAssertEqual(o.model.phase, .open)
        _ = try await ask(o.raw, .list, [o.session])
    }

    func testARequestNeedsTheRunningSession() async throws {
        let o = try await ready()
        for op in [Op.state, .list, .cancelRotation] { await assertThrows(.sessionExpired) { _ = try await ask(o.raw, op, [.number(1)]) } }
        for (name, op, values, _) in guarded(o) {
            await assertThrows(.sessionExpired, name) { _ = try await ask(o.raw, op, [.number(1)] + values.dropFirst()) }
        }
        XCTAssertEqual(rig.touch.texts, [], "the owner is not even asked")
        XCTAssertEqual(o.model.phase, .open, "a wrong number closes nothing")
        _ = try await ask(o.raw, .list, [o.session])
    }

    /// The agent opens only what it was handed, never a place that a message names.
    func testAPathInAMessageIsNeverUsed() async throws {
        let o = try await ready()
        let here = root.appending(path: "named-by-client")
        await assertThrows(.badRequest) { _ = try await ask(o.raw, .backup, [o.session, .text(here.path), .number(1), .text(password)]) }
        let given = root.appending(path: "handed-over")
        FileManager.default.createFile(atPath: given.path, contents: nil)
        let file = try FileHandle(forUpdating: given)
        _ = try await ask(o.raw, .backup, [o.session, .text(here.path), .number(1), .text(password)], file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: here.path))
        XCTAssertGreaterThan(try Data(contentsOf: given).count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "exchange").path), [])
        // A pipe could keep the agent waiting for ever.
        let pipe = Pipe()
        await assertThrows(.storage) { _ = try await ask(o.raw, .verifyBackup, [.text(""), .number(1), .text(password)], pipe.fileHandleForReading) }
    }

    func testAnImportIsReadFromTheOpenFileAndCopiedNowhere() async throws {
        let m = try await opened()
        let file = root.appending(path: "x.1pux")
        try Data("not a zip".utf8).write(to: file)
        await assertThrows(.notAnExport) { _ = try await m.previewImport(file) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "exchange").path))
        await assertThrows(.notFound) { try await m.commitImport(request: UUID(), [0]) }
        await assertThrows(.notFound) { _ = try await m.previewImport(root.appending(path: "missing.1pux")) }
        XCTAssertEqual(rig.touch.texts, [])
    }

    func testAnImportAsksForWhatWasLookedAtLast() async throws {
        let m = try await opened()
        func export(_ n: Int) throws -> URL {
            let folder = root.appending(path: "export\(n)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let items = (0..<n).map { ["categoryUuid": "005", "overview": ["title": "Item \($0)"], "details": ["password": "dummy"]] as [String: Any] }
            let all = ["accounts": [["vaults": [["items": items]]]]]
            try JSONSerialization.data(withJSONObject: all).write(to: folder.appending(path: "export.data"))
            let zip = Process()
            (zip.executableURL, zip.currentDirectoryURL) = (URL(filePath: "/usr/bin/zip"), folder)
            zip.arguments = ["-q", "x.1pux", "export.data"]
            try zip.run()
            zip.waitUntilExit()
            return folder.appending(path: "x.1pux")
        }
        let (two, three) = (try export(2), try export(3))
        let first = try await m.previewImport(two)
        XCTAssertEqual(first.items.count, 2)
        let second = VaultClient(rig.transport())
        rig.touch.meanwhile = {
            _ = try await background { try second.previewImport(try XCTUnwrap(try second.look(again: false).open), three) }
        }
        for wrong in [[], [0, 1, 2]] as [Set<Int>] { await assertThrows(.badRequest) { try await m.commitImport(request: UUID(), wrong) } }
        XCTAssertEqual(rig.touch.texts, [], "nothing that cannot be done is asked")
        await assertThrows(.notConfirmed) { try await m.commitImport(request: UUID(), [0]) }
        XCTAssertEqual(rig.touch.texts, ["Gluonの画面から、書き出したファイルの1件を取り込み"])
        XCTAssertEqual(rig.engine.count(.commitImport), 0)
        rig.touch.meanwhile = nil
        try await m.commitImport(request: UUID(), [0, 2])
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、書き出したファイルの2件を取り込み")
        XCTAssertEqual(m.items.count, 2)
    }

    /// Everything that shows, sends or destroys something, with the question each one asks.
    private func guarded(_ o: Open) -> [(String, UInt32, [Value], String)] {
        let (s, id, rev) = (o.session, Value.bytes(o.item.id), Value.bytes(o.item.revision))
        let request = Value.bytes(Data(count: 16))
        func edit(_ change: (inout Patch) -> Void) -> [Value] { [s, request, id, rev, patch(change)] }
        let on = "Gluonの画面から、example.testの「Example」（ユーザー名「me」）"
        return [
            ("reveal", Op.reveal.rawValue, [s, id, .number(1), .number(0)], "\(on)のパスワードを表示"),
            ("notes", Op.reveal.rawValue, [s, id, .number(2), .number(0)], "\(on)のメモを表示"),
            ("code", Op.oneTimeCode.rawValue, [s, id, .number(0)], "\(on)のワンタイムコードを表示"),
            ("copy", AgentOp.copy.rawValue, [s, id, .number(1), .number(0)], "\(on)のパスワードをコピー"),
            ("copy code", AgentOp.copy.rawValue, [s, id, .number(4), .number(0)], "\(on)のワンタイムコードをコピー"),
            ("delete", Op.delete.rawValue, [s, request, id, rev], "\(on)を削除"),
            ("forget earlier", Op.arrange.rawValue, [s, request, id, rev, .flag(false), .flag(false), .list([]), .flag(false), .flag(false), .text("")], "\(on)の前の中身を削除"),
            ("edit secret", Op.edit.rawValue, edit { $0.secret = "x" }, "\(on)を変更（パスワード）"),
            ("edit code", Op.edit.rawValue, edit { $0.oneTimeCode = "" }, "\(on)を変更（ワンタイムコードの設定）"),
            ("edit notes", Op.edit.rawValue, edit { ($0.title, $0.notes) = ("T", "x") }, "\(on)を変更（名前を「T」に、メモ）"),
            ("edit fields", Op.edit.rawValue, edit { $0.fields = [] }, "\(on)を変更（追加の欄）"),
            ("edit name", Op.edit.rawValue, edit { $0.title = "Wi-Fi" }, "\(on)を変更（名前を「Wi-Fi」に）"),
            ("edit user", Op.edit.rawValue, edit { $0.username = "you" }, "\(on)を変更（ユーザー名を「you」に）"),
            ("edit sites", Op.edit.rawValue, edit { $0.sites = [Site(url: "https://日本.com", wholeSite: true)] },
             "\(on)を変更（サイトに追加: xn--wgv71a.com（サイト全体）、サイトから削除: example.test）"),
            ("cancel rotation", Op.cancelRotation.rawValue, [s], "Gluonの画面から、途中で止まった鍵の入れ替えを取り消し"),
        ]
    }

    func testEveryGuardedRequestAsksInFixedWordsAndANoReleasesNothing() async throws {
        let o = try await ready()
        rig.touch.owner = .no
        for (name, op, values, text) in guarded(o) {
            rig.engine.ops.withLock { $0 = [] }
            await assertThrows(.notConfirmed, name) { _ = try await ask(o.raw, op, values) }
            XCTAssertEqual(rig.touch.texts.last, text)
            XCTAssertTrue(rig.engine.ops.withLock { Set($0) }.isSubset(of: [.list]), name)
            XCTAssertNil(rig.clipboard.text)
            rig.clock.advance(Gate.cancelWindow) // so that this is not taken for a flood
        }
        XCTAssertEqual(rig.touch.texts.count, guarded(o).count)
        XCTAssertEqual(rig.touch.cancelled, guarded(o).count, "no prompt is good for a second question")
        try await o.model.edit(o.item, Patch())
        XCTAssertEqual(rig.touch.texts.count, guarded(o).count, "nothing to save, nothing to ask")
        await assertThrows(.badRequest) { _ = try await ask(o.raw, .edit, [o.session, .bytes(Data(count: 16)), .bytes(o.item.id), .bytes(o.item.revision), Patch().value]) }
    }

    func testAYesCountsForOneRequest() async throws {
        let o = try await ready()
        let one = guarded(o)[0]
        for n in 1...2 {
            _ = try await ask(o.raw, one.1, one.2)
            XCTAssertEqual(rig.touch.texts.count, n)
        }
    }

    /// Whatever happens while the owner looks at the question, a yes afterwards releases nothing.
    func testNothingIsReleasedIfSomethingHappensInBetween() async throws {
        let o = try await ready()
        let rig = rig!
        let (s, id, rev) = (o.session, Value.bytes(o.item.id), Value.bytes(o.item.revision))
        let reveal: [Value] = [s, id, .number(1), .number(0)]
        // Past the agent, as nothing can change an item while a question is open.
        func renamed() throws {
            let edit = Message.of(s, .bytes(Data(count: 16)), id, rev, patch { $0.title = "Other" })
            _ = try RustVault().call(rig.engine.handle.withLock { $0 }, .edit, edit)
        }

        rig.touch.answersLate = true
        rig.touch.meanwhile = { rig.clock.advance(.seconds(30)) }
        await assertThrows(.notConfirmed, "too late") { _ = try await ask(o.raw, .reveal, reveal) }

        rig.touch.meanwhile = { try renamed() }
        await assertThrows(.revisionConflict, "edited") { _ = try await ask(o.raw, .reveal, reveal) }

        rig.touch.meanwhile = { rig.agent.lock() }
        await assertThrows(.sessionExpired, "locked") { _ = try await ask(o.raw, .reveal, reveal) }
        await eventually { o.model.phase == .locked }

        // Locked and opened again: the yes was for the session before.
        rig.touch.meanwhile = nil
        try await o.model.unlock(.password(password))
        let look = try await background { try VaultClient(o.raw).look(again: false) }
        let now = Value.number(try XCTUnwrap(look.open).number)
        rig.touch.meanwhile = {
            rig.touch.meanwhile = nil
            rig.agent.lock()
            try await o.model.unlock(.password(password))
        }
        await assertThrows(.sessionExpired, "another session") { _ = try await ask(o.raw, .reveal, [now] + reveal.dropFirst()) }
        XCTAssertEqual(rig.engine.count(.reveal), 0)
    }

    /// The vault may be busy with something long after the yes.
    func testAYesThatWaitedTooLongReleasesNothing() async throws {
        let m = try await opened(), engine = rig.engine, clock = rig.clock
        try await m.add(.login, login("one"), request: UUID())
        m.selection = m.items[0].id
        // The last look at the item is in the same turn as the work, after the yes.
        let asked = Mutex(false)
        rig.touch.meanwhile = { asked.withLock { $0 = true } }
        engine.before.withLock { $0 = { op in if op == .list, asked.withLock({ $0 }) { clock.advance(.seconds(31)) } } }
        await assertThrows(.notConfirmed) { try await m.reveal(.secret) }
        XCTAssertEqual(engine.count(.reveal), 0)
        XCTAssertEqual(m.revealed, [:])
        engine.before.withLock { $0 = nil }
        try await m.reveal(.secret)
        XCTAssertEqual(engine.count(.reveal), 1)
    }

    func testAPromptThatNobodyAnswersEnds() async throws {
        let o = try await ready(promptLimit: .milliseconds(100))
        rig.touch.owner = .silent
        await assertThrows(.notConfirmed) { try await o.model.reveal(.secret) }
        XCTAssertEqual(rig.touch.cancelled, 1)
        XCTAssertEqual(rig.engine.count(.reveal), 0)
    }

    func testASecondQuestionIsRefusedNotQueued() async throws {
        let o = try await ready()
        rig.touch.owner = .silent
        let first = Task { try await o.model.reveal(.secret) }
        await eventually { self.rig.touch.texts.count == 1 }
        await assertThrows(.promptOpen) { _ = try await ask(o.raw, .delete, [o.session, .bytes(Data(count: 16)), .bytes(o.item.id), .bytes(o.item.revision)]) }
        XCTAssertEqual(rig.touch.texts.count, 1)
        rig.agent.lock()
        await assertThrows(.sessionExpired) { try await first.value }
        XCTAssertEqual(rig.touch.cancelled, 1)
        XCTAssertEqual(rig.engine.count(.reveal) + rig.engine.count(.delete), 0)
    }

    func testAClientThatLeavesTakesItsQuestionWithIt() async throws {
        let o = try await ready()
        rig.touch.owner = .silent
        let (values, id): ([Value], UInt32) = ([o.session, .bytes(o.item.id), .number(1), .number(0)], AgentOp.copy.rawValue)
        let leaving = rig.connection()
        leaving.remoteObjectInterface = NSXPCInterface(with: AgentLink.self)
        leaving.activate()
        var bytes = [UInt8]()
        Value.list(values).write(to: &bytes)
        (leaving.remoteObjectProxy as? any AgentLink)?.send(id, Data(bytes), nil) { _, _ in }
        await eventually { self.rig.touch.texts.count == 1 }
        leaving.invalidate()
        await eventually { self.rig.touch.cancelled == 1 }
        // The way is free again, and the vault is still open.
        rig.touch.owner = .yes
        try await o.model.copy(.secret)
        XCTAssertEqual(rig.clipboard.text, "dummy-secret")
    }

    func testThreeCancelsInAMinuteEndTheQuestionsForFiveMinutes() async throws {
        let o = try await ready()
        rig.touch.owner = .no
        for _ in 0..<2 { await assertThrows(.notConfirmed) { try await o.model.reveal(.secret) } }
        rig.clock.advance(.seconds(61))
        for _ in 0..<3 { await assertThrows(.notConfirmed) { try await o.model.reveal(.secret) } }
        rig.touch.owner = .yes
        let asked = rig.touch.texts.count
        await assertThrows(.tooManyCancels) { try await o.model.reveal(.secret) }
        // A new connection is the same client.
        await assertThrows(.tooManyCancels) { _ = try await ask(rig.transport(), .reveal, [o.session, .bytes(o.item.id), .number(1), .number(0)]) }
        XCTAssertEqual(rig.touch.texts.count, asked)
        rig.clock.advance(.seconds(5 * 60))
        try await o.model.reveal(.secret)
        XCTAssertEqual(o.model.revealed, [.secret: "dummy-secret"])
    }

    func testGivingUpAVaultThatWorksAsksFirst() async throws {
        let m = try await opened()
        m.lock()
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.create(password: other, startingOver: true) }
        XCTAssertEqual(rig.touch.texts, ["Gluonの画面から、今の保管庫の使用をやめて、空の保管庫で開始"])
        XCTAssertEqual(rig.engine.count(.create), 1)
        try await m.unlock(.password(password))
    }

    /// The vault has opened, but the lock came before anybody was told.
    func testALockOrAClientThatLeavesWhileOpeningWins() async throws {
        let m = try await opened()
        let agent = rig.agent
        let raw = VaultClient(rig.transport())
        func meanwhile(_ op: Op, _ act: @escaping @MainActor @Sendable () -> Void) {
            rig.engine.after.withLock {
                $0 = { if $0 == op { DispatchQueue.main.sync { MainActor.assumeIsolated(act) } } }
            }
        }
        func assertLocked(_ note: String) async throws {
            rig.engine.after.withLock { $0 = nil }
            let look = try await background { try raw.look(again: false) }
            XCTAssertNil(look.open, note)
        }
        m.lock()
        await m.refreshTouchID()
        meanwhile(.unlockDevice) { agent.lock() }
        await assertThrows(.sessionExpired) { _ = try await background { try raw.unlockByTouch() } }
        try await assertLocked("touch")
        meanwhile(.unlockEnrolling) { agent.lock() }
        await assertThrows(.sessionExpired) { _ = try await background { try raw.unlock(.password(password)) } }
        try await assertLocked("password")
        let around = rig.around
        meanwhile(.unlockEnrolling) { around.screenLocked = true } // and nobody told us
        await assertThrows(.sessionExpired) { _ = try await background { try raw.unlock(.password(password)) } }
        around.screenLocked = false
        try await assertLocked("screen")

        let locks = rig.engine.count(.lock)
        let leaving = rig.connection()
        leaving.remoteObjectInterface = NSXPCInterface(with: AgentLink.self)
        leaving.activate()
        let (left, gone) = (expectation(description: "left"), DispatchSemaphore(value: 0))
        rig.engine.after.withLock {
            $0 = { op in
                guard op == .unlockEnrolling else { return }
                left.fulfill()
                gone.wait()
            }
        }
        var bytes = [UInt8]()
        Value.list([.number(1), .text(password)]).write(to: &bytes)
        (leaving.remoteObjectProxy as? any AgentLink)?.send(Op.unlock.rawValue, Data(bytes), nil) { _, _ in }
        await fulfillment(of: [left], timeout: 30)
        leaving.invalidate()
        try await Task.sleep(for: .milliseconds(300))
        gone.signal()
        await eventually { self.rig.engine.count(.lock) > locks }
        try await assertLocked("left")
    }

    /// A second lock must not get lost behind the first one that an unlock is waiting for.
    func testALockWhileWaitingForAnEarlierLockWins() async throws {
        let m = try await opened()
        m.lock()
        await m.refreshTouchID()
        let (agent, caller) = (rig.agent, Caller())
        agent.joined(caller)
        let requests: [(UInt32, Data)] = [
            (Op.unlock.rawValue, message(.number(1), .text(password))), (Op.unlock.rawValue, message(.number(2), .text("x"))),
            (AgentOp.unlockByTouch.rawValue, message()), (Op.create.rawValue, message(.text(other), .flag(true))),
            (Op.create.rawValue, message(.text(other), .flag(false))),
        ]
        for (op, request) in requests {
            for again in [{ agent.lock() }, { [rig] in rig!.around.screenLocked = true }] as [@MainActor () -> Void] {
                rig.around.screenLocked = false
                let hold = Hold(rig, .lock)
                agent.lock()
                await fulfillment(of: [hold.reached], timeout: 30)
                rig.engine.ops.withLock { $0 = [] }
                let asked = rig.touch.texts.count
                let answer = Task { await agent.answer(op, request, nil, from: caller).0 }
                for _ in 0..<10 { await Task.yield() } // until it waits for the lock
                again()
                hold.release()
                let code = await answer.value
                if rig.around.screenLocked == true, op == Op.create.rawValue { continue } // opens nothing
                XCTAssertTrue([.sessionExpired, .cannotWatch, .passwordNeeded].contains(Failure(rawValue: code)), "\(op): \(code)")
                XCTAssertTrue(rig.engine.ops.withLock { $0 }.allSatisfy { $0 == .lock }, "\(op)")
                XCTAssertEqual(rig.touch.texts.count, asked)
            }
        }
    }

    /// The lock reaches the vault first and the unlock after it, so the vault must be closed once more.
    func testALockJustBeforeTheVaultOpensLeavesNoKeys() async throws {
        let m = try await opened()
        m.lock()
        await m.refreshTouchID()
        let agent = rig.agent, raw = VaultClient(rig.transport())
        for waiting in [true, false] {
            let engine = rig.engine
            engine.done.withLock { $0 = [] }
            engine.before.withLock {
                $0 = { op in
                    guard op == .unlockEnrolling else { return }
                    DispatchQueue.main.sync { MainActor.assumeIsolated { agent.lock(waiting: waiting) } }
                    while engine.done.withLock({ $0 }) != [.lock] { usleep(1000) }
                }
            }
            await assertThrows(.sessionExpired) { _ = try await background { try raw.unlock(.password(password)) } }
            XCTAssertEqual(engine.done.withLock { $0 }, [.lock, .unlockEnrolling, .lock], "\(waiting)")
        }
    }

    /// The Mac waits with going to sleep only as long as this call takes.
    func testLeavingReturnsOnlyWhenTheKeysAreGone() async throws {
        _ = try await opened()
        let before = rig.engine.count(.lock)
        rig.around.leave()
        XCTAssertEqual(rig.engine.count(.lock), before + 1)
    }

    /// It left while its item was looked up, when there was no question yet to take back.
    func testNoQuestionForAClientThatHasLeft() async throws {
        let o = try await ready()
        let (agent, caller) = (rig.agent, Caller())
        agent.joined(caller)
        let hold = Hold(rig, .list)
        let request = message(o.session, .bytes(o.item.id), .number(1), .number(0))
        let answer = Task { await agent.answer(Op.reveal.rawValue, request, nil, from: caller).0 }
        await fulfillment(of: [hold.reached], timeout: 30)
        agent.left(caller.id)
        hold.release()
        let code = await answer.value
        XCTAssertEqual(code, Failure.sessionExpired.rawValue)
        o.model.lock()
        await o.model.refreshTouchID()
        let touch = await agent.answer(AgentOp.unlockByTouch.rawValue, message(), nil, from: caller).0
        XCTAssertEqual(touch, Failure.sessionExpired.rawValue)
        XCTAssertEqual(rig.touch.texts, [])
    }

    func testAQuestionNamesTheFieldAndOnlyOneThatExists() async throws {
        let m = try await opened()
        var d = Draft()
        d.title = "Card"
        for (name, value) in [("hint", "dog"), ("PIN", "0000"), ("PIN", "1111")] {
            var f = Draft.Field(name: name)
            f.value = value
            d.fields.append(f)
        }
        try await m.add(.login, d.patch, request: UUID())
        try await m.reveal(.field(1))
        try await m.copy(.field(2))
        XCTAssertEqual(rig.touch.texts, ["Gluonの画面から、「Card」の2番目の追加の欄「PIN」を表示", "Gluonの画面から、「Card」の3番目の追加の欄「PIN」をコピー"])
        await assertThrows(.notFound) { try await m.reveal(.field(3)) }
        XCTAssertEqual(rig.touch.texts.count, 2)
    }

    /// The owner says yes to what is read, so all of it must be there and mean what the vault will do.
    func testAnAddressThatCannotBeShownIsNotAskedFor() async throws {
        let o = try await ready()
        func edit(_ sites: [String]) async throws {
            var p = Patch()
            p.sites = sites.map { Site(url: $0) }
            try await o.model.edit(o.item, p)
        }
        await assertThrows(.tooManySites) { try await edit((1...4).map { "https://\($0).test" }) }
        await assertThrows(.badSite) { try await edit(["https://me@bank.test"]) }
        XCTAssertEqual(rig.touch.texts, [])
        try await edit(["https://evil.test\\@bank.test/"])
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、example.testの「Example」（ユーザー名「me」）を変更（サイトに追加: evil.test、サイトから削除: example.test）")
    }

    /// The file is read back, whatever the disk said when it was written.
    func testABackupThatDoesNotReadBackIsNoBackup() async throws {
        let o = try await ready()
        let given = root.appending(path: "handed-over")
        try Data(count: 3 << 20).write(to: given) // longer than the backup, so its end stays
        let file = try FileHandle(forUpdating: given)
        await assertThrows(.storage) { _ = try await ask(o.raw, .backup, [o.session, .text(""), .number(1), .text(password)], file) }
    }

    /// Nothing answers behind the agent. A new window must say so instead of waiting for ever.
    func testAStuckVaultIsNoticed() async throws {
        let m = try await opened()
        let hold = Hold(rig, .state)
        let stuck = Task { try await m.add(.login, login("Example"), request: UUID()) }
        await fulfillment(of: [hold.reached], timeout: 30)
        let next = AppModel(rig.transport(patience: 0.3))
        await next.start()
        XCTAssertEqual(next.phase, .unavailable(Failure.unreachable.message))
        hold.release()
        try await stuck.value
        await next.start()
        XCTAssertEqual(next.phase, .open)
    }

    // MARK: Who may connect

    func testAnotherTeamGetsNothingInEitherDirection() async throws {
        let foreign = "ABCDE12345"
        let guarded = Rig(root.appending(path: "guarded"), team: foreign)
        for p in [Program.app, .autofill, .chromeHost, .safari, .cli] {
            await assertThrows(.unreachable, "the agent refuses us") { try await background { [t = guarded.transport(as: p)] in try t.greet() } }
        }
        XCTAssertEqual(guarded.engine.ops.withLock { $0 }, [])
        let open = newRig()
        await assertThrows(.impostor, "we refuse the agent") {
            _ = try await background { [t = open.transport(team: foreign)] in try VaultClient(t).unlock(.password(password)) }
        }
        for p in [Program.autofill, .chromeHost, .safari] {
            await assertThrows(.impostor, "we refuse the agent") {
                _ = try await background { [t = open.transport(as: p, team: foreign)] in try FillClient(t).find(.password, .address("https://a.test")) }
            }
        }
        await assertThrows(.impostor, "we refuse the agent") {
            _ = try await background { [t = open.transport(as: .cli, team: foreign)] in try CLIClient(t).read("op://Gluon/a/password") }
        }
        XCTAssertEqual(open.engine.count(.unlockEnrolling), 0)
    }

    func testAnOlderAgentIsNotToldAnything() async throws {
        let t = newRig().transport(build: "newer")
        await assertThrows(.outdated) { _ = try await background { try VaultClient(t).unlock(.password(password)) } }
        XCTAssertEqual(rig.engine.count(.unlockEnrolling), 0)
    }

    func testRequirementsAreValidAndAMissingTeamMeansNoService() {
        for p in [Program.app, .agent, .autofill, .chromeHost, .safari, .cli] {
            var r: SecRequirement?
            for developerID in [false, true] {
                let text = p.requirement(team: "ABCDE12345", developerID: developerID)
                XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &r), errSecSuccess)
                XCTAssertTrue(text.contains("identifier \"\(p.id)\"") && text.contains("get-task-allow"))
                XCTAssertEqual(text.contains("100.6.1.13"), developerID)
            }
        }
        let agent = newRig().agent
        var names = [String]()
        for p in [Program.app, .autofill, .chromeHost, .safari, .cli] {
            XCTAssertNil(Door(agent, for: p).listener(team: nil))
            XCTAssertNotNil(Door(agent, for: p).listener(team: "ABCDE12345") {
                names.append($0)
                return .anonymous()
            })
            XCTAssertNotNil(try? XPCTransport.connection(as: p, team: "ABCDE12345") {
                XCTAssertEqual($0, names.last, "both ends mean the same service")
                return rig.connection(as: p)
            })
            XCTAssertThrowsError(try XPCTransport.connection(as: p, team: nil)) { XCTAssertEqual($0 as? Failure, .unsigned) }
        }
        XCTAssertEqual(names, ["admin", "fill", "browser", "safari", "cli"].map { "ABCDE12345.com.quantum-box.gluon-dev.\($0)" })
        XCTAssertNil(Door(agent, for: .agent).listener(team: "ABCDE12345") { _ in .anonymous() })
        XCTAssertNil(Identity.team, "the tests are not signed by a team")
        XCTAssertThrowsError(try XPCTransport().greet()) { XCTAssertEqual($0 as? Failure, .unsigned) }
        XCTAssertFalse(Identity.holds(keychainGroup: "ABCDE12345.com.quantum-box.gluon-dev.agent"))
    }

    /// The window clears itself if the agent ends.
    func testAnAgentThatEndsClosesTheWindow() async throws {
        let m = try await opened()
        try await m.add(.login, login("Example"), request: UUID())
        rig.dropConnections()
        await eventually { m.items.isEmpty }
        guard case .unavailable = m.phase else { return XCTFail("\(m.phase)") }
        await m.start() // over a new connection
        XCTAssertEqual(m.items.map(\.title), ["Example"])
    }
}

@MainActor final class TouchUnlockTests: RigCase {
    private func locked() async throws -> AppModel {
        let m = try await opened()
        m.lock()
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        return m
    }
    private func assertEnded(_ m: AppModel, _ why: String, line: UInt = #line) async {
        if m.phase == .open { m.lock() }
        await m.refreshTouchID()
        XCTAssertFalse(m.touchID, why, line: line)
        let asked = rig.touch.texts.count
        await assertThrows(.passwordNeeded, why, line: line) { try await m.unlockByTouch() }
        XCTAssertEqual(rig.touch.texts.count, asked, why, line: line)
    }

    func testOneFingerOpensItWithOneQuestion() async throws {
        let m = try await locked()
        try await m.unlockByTouch()
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(rig.touch.texts, ["保管庫のロックを解除"])
        m.lock()
        try await m.unlockByTouch() // and again, until something ends it
    }

    /// It was typed once, and perhaps hidden. A slip has to show while there is little to lose.
    func testANewVaultNeedsItsPasswordOnceMore() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        try await m.create(password: password)
        XCTAssertEqual(m.phase, .open)
        let backup = root.appending(path: "backup")
        _ = try await m.backup(to: backup, .password(password))
        await assertEnded(m, "made")
        XCTAssertTrue(m.touchLater)
        try await m.unlock(.password(password))
        m.lock()
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        try await m.restore(backup, .password(password), newPassword: other, settingAside: true)
        XCTAssertEqual(m.phase, .open)
        await assertEnded(m, "restored")
        try await m.unlock(.password(other))
    }

    func testARestartedAgentNeedsThePassword() async throws {
        _ = try await locked()
        let m = AppModel(newRig().transport())
        await m.start()
        await assertEnded(m, "restarted")
        try await m.unlock(.password(password))
    }

    func testWhatEndsIt() async throws {
        let m = try await locked()
        let rig = rig!
        func again() async throws {
            if m.phase != .open { try await m.unlock(.password(password)) }
            m.lock()
            await m.refreshTouchID()
            XCTAssertTrue(m.touchID)
        }
        rig.clock.advance(Enrolment.life - .seconds(1))
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        try await m.unlockByTouch() // does not start a new two weeks
        m.lock()
        rig.clock.advance(.seconds(1))
        await assertEnded(m, "14 days")

        try await again()
        rig.touch.owner = .wrongFinger
        for n in 1...5 { await assertThrows(n < 5 ? .notConfirmed : .passwordNeeded) { try await m.unlockByTouch() } }
        rig.touch.owner = .yes
        await assertEnded(m, "5 failures")

        try await again()
        rig.touch.fingers = Data([1, 2])
        await assertEnded(m, "changed fingers")
        try await again()
        rig.touch.fingers = Data()
        await assertEnded(m, "no fingers left")
        rig.touch.fingers = Data([1])

        try await again()
        try await m.unlockByTouch()
        let code = try await m.prepareRecovery(.password(password))
        try await m.confirmRecovery(kept: code)
        await assertEnded(m, "new recovery code")

        try await again()
        try await m.unlock(.recoveryCode(code))
        await assertEnded(m, "opened by the recovery code")

        try await again()
        try await m.unlockByTouch()
        let backup = root.appending(path: "backup")
        _ = try await m.backup(to: backup, .password(password))
        let new = try await m.prepareRotation(.password(password))
        try await m.rotate(kept: new, newPassword: other)
        await assertEnded(m, "keys replaced")

        // The new vault opens by the password at once, so look at what the agent did before that.
        let old = root.appending(path: "vault/current")
        let before = try Data(contentsOf: old)
        try await m.restore(backup, .password(password), newPassword: password, settingAside: true)
        XCTAssertNotEqual(try Data(contentsOf: old), before)
        XCTAssertGreaterThanOrEqual(rig.engine.count(.forgetDevice), 6)
    }

    /// As with the lid closed. A page can make the agent look at any moment, so looking must not cost
    /// the owner anything.
    func testASensorThatIsAwayForAMomentEndsNothing() async throws {
        let m = try await locked()
        let chrome = FillClient(rig.transport(as: .chromeHost)), page = FillClient.Page.address("https://example.test")
        rig.touch.fingers = nil
        let r = try await background { try chrome.find(.password, page) }
        XCTAssertEqual(r.ready, .openGluon)
        await m.refreshTouchID()
        XCTAssertFalse(m.touchID)
        await assertThrows(.passwordNeeded) { try await m.unlockByTouch() }
        XCTAssertEqual(rig.touch.texts, [])
        rig.touch.fingers = Data([1])
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        try await m.unlockByTouch()
        XCTAssertEqual(rig.engine.count(.forgetDevice), 0)
    }

    /// Changed while the prompt is open: the enclave's key refuses, whatever we believe.
    func testFingersChangedDuringThePromptOpenNothing() async throws {
        let m = try await locked()
        rig.touch.meanwhile = { [rig] in rig!.touch.fingers = Data([9]) }
        await assertThrows(.passwordNeeded) { try await m.unlockByTouch() }
        XCTAssertEqual(rig.engine.count(.unlockDevice), 0)
    }

    func testALockDuringThePromptOpensNothing() async throws {
        let m = try await locked()
        rig.touch.answersLate = true
        rig.touch.meanwhile = { [rig] in rig!.around.leave() }
        await assertThrows(.notConfirmed) { try await m.unlockByTouch() }
        XCTAssertEqual(rig.engine.count(.unlockDevice), 0)
        XCTAssertEqual(m.phase, .locked)
    }

    func testARefusedVaultForgetsIt() async throws {
        let m = try await locked()
        rig.engine.failing.withLock { $0[.unlockDevice] = .rollbackRejected }
        await assertThrows(.rollbackRejected) { try await m.unlockByTouch() }
        XCTAssertEqual(m.refused, .rollbackRejected)
        rig.engine.failing.withLock { $0 = [:] }
        await assertEnded(m, "refused")
    }

    func testWithoutTouchIDThePasswordStillWorks() async throws {
        let m = AppModel(newRig().transport())
        rig.touch.fingers = nil
        await m.start()
        try await m.create(password: password)
        XCTAssertEqual(m.phase, .open)
        await assertEnded(m, "none")
    }

    /// The real enclave parts, as far as they go without a finger.
    func testTheMacsOwnQuestionCanBeWithdrawn() async {
        let p = ThisMacTouch().prompt()
        p.cancel()
        do {
            try await p.confirm("never shown")
            XCTFail("a withdrawn question was answered")
        } catch {}
    }
}

final class PromptTextTests: XCTestCase {
    private func item(_ title: String, _ sites: [Site] = [], damaged: Bool = false) -> Item {
        Item(id: Data(), revision: Data(), kind: .login, title: title, username: "", sites: sites, hasSecret: true, hasNotes: false,
             hasCode: false, fields: [], passkeys: [], damaged: damaged)
    }

    func testATitleCannotWriteTheQuestion() {
        XCTAssertEqual(PromptText.delete(item("a\nb\u{0}\u{202e}c\u{2066}d\u{200b}\u{2028}e")), "Gluonの画面から、「abcde」を削除")
        XCTAssertEqual(PromptText.delete(item("x」を表示。「y")), "Gluonの画面から、「x』を表示。『y」を削除")
        XCTAssertEqual(PromptText.clean(String(repeating: "a", count: 60)).count, 60)
        XCTAssertEqual(PromptText.clean(String(repeating: "a", count: 61)), String(repeating: "a", count: 59) + "…")
        XCTAssertEqual(PromptText.clean("e" + String(repeating: "\u{301}", count: 1000)).unicodeScalars.count, 60)
        XCTAssertEqual(PromptText.delete(item("", damaged: true)), "Gluonの画面から、読めない項目を削除")
    }

    func testAnAddressIsShownAsItIsSent() {
        func host(_ s: String) -> String? { PromptText.host(Site(url: s)) }
        XCTAssertEqual(host("https://EXAMPLE.com:8443/path"), "example.com:8443")
        XCTAssertEqual(host("https://\u{430}pple.com"), "xn--pple-43d.com")
        XCTAssertEqual(host("HTTP://localhost:80"), "http://localhost")
        XCTAssertEqual(host("https://evil.test\\@bank.test/"), "evil.test")
        XCTAssertEqual(host("https://evil.test\\.bank.test"), "evil.test")
        for bad in ["nonsense", "http://a.test", "https://user@bank.test", "https://a b.test"] { XCTAssertNil(host(bad), bad) }
        XCTAssertEqual(host("https://example.com." + String(repeating: "a", count: 60) + ".evil.test"), "…" + String(repeating: "a", count: 49) + ".evil.test")
    }

    func testNewPlacesAreAllNamedAndTheRestIsCounted() throws {
        func edit(_ sites: [String], from: [String]) throws -> String {
            var p = Patch()
            p.sites = sites.map { Site(url: $0) }
            return try PromptText.edit(item("T", from.map { Site(url: $0) }), try Message(Self.bytes(p.value)))
        }
        let (old, new) = ((1...5).map { "https://old\($0).test" }, (1...3).map { "https://\($0).test" })
        XCTAssertEqual(
            try edit(new, from: ["router.local"] + old),
            "Gluonの画面から、old1.test（ほか4件）の「T」を変更（サイトに追加: 1.test、2.test、3.test、サイトから削除: 読めないアドレス、old1.test、old2.test（ほか3件））")
        XCTAssertThrowsError(try edit(new + ["https://evil.test"], from: [])) { XCTAssertEqual($0 as? Failure, .tooManySites) }
        XCTAssertEqual(PromptText.commitImport(12), "Gluonの画面から、書き出したファイルの12件を取り込み")
        XCTAssertEqual(PromptText.restore, "Gluonの画面から、今の保管庫の使用をやめて、バックアップから復元")
    }
    private static func bytes(_ v: Value) -> [UInt8] {
        var out = [UInt8]()
        v.write(to: &out)
        return out
    }
}

@MainActor final class AgentSetupTests: XCTestCase {
    private final class FakeMac: Registration {
        var status = Registered.no
        var afterRegister = Registered.yes
        var calls: [String] = []
        var keepsTheOldOne = false
        func register() throws {
            calls.append("register")
            status = afterRegister
            if status == .waiting { throw CocoaError(.featureUnsupported) }
        }
        func unregister() async throws {
            calls.append("unregister")
            if keepsTheOldOne { throw CocoaError(.featureUnsupported) }
            status = .no
        }
        func openSettings() { calls.append("settings") }
    }
    private final class Answers: Sendable {
        let next: Mutex<[Failure?]>
        init(_ a: [Failure?]) { next = Mutex(a) }
        func greet() throws { if let f = next.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw f } }
    }
    private func setup(_ mac: FakeMac, _ answers: [Failure?] = [], signed: Bool = true, placed: Bool = true) -> AgentSetup {
        let a = Answers(answers)
        return AgentSetup(mac, signed: signed, placed: placed) { try a.greet() }
    }

    func testTheFirstRunExplainsBeforeItRegisters() async {
        let mac = FakeMac(), s = setup(mac)
        await s.look()
        XCTAssertEqual(s.step, .explain)
        XCTAssertEqual(mac.calls, [])
        await s.register()
        XCTAssertEqual(s.step, .ready)
        XCTAssertEqual(mac.calls, ["register"])
    }

    func testOnlyTheOwnersButtonOpensTheSettings() async {
        let mac = FakeMac(), s = setup(mac)
        mac.afterRegister = .waiting
        await s.register()
        XCTAssertEqual(s.step, .approval)
        XCTAssertEqual(mac.calls, ["register"])
        await s.look()
        XCTAssertEqual(s.step, .approval)
        await s.allow()
        XCTAssertEqual(mac.calls, ["register", "settings"])
        mac.status = .yes
        await s.look()
        XCTAssertEqual(s.step, .ready)
    }

    func testAnOldAgentIsReplacedOnceNotForEver() async {
        let mac = FakeMac()
        mac.status = .yes
        var s = setup(mac, [.outdated, nil])
        await s.look()
        XCTAssertEqual(s.step, .ready)
        XCTAssertEqual(mac.calls, ["unregister", "register"])
        mac.calls = []
        s = setup(mac, [.outdated, .outdated, .outdated])
        await s.look()
        XCTAssertEqual(s.step, .trouble(.outdated))
        XCTAssertEqual(mac.calls, ["unregister", "register"])
    }

    /// Anything else is shown to the owner. In particular an impostor is not simply tried again.
    func testTroubleIsShownAndNotRepaired() async {
        let mac = FakeMac()
        mac.status = .yes
        for f in [Failure.unreachable, .impostor] {
            let s = setup(mac, [f, nil])
            await s.look()
            XCTAssertEqual(s.step, .trouble(f))
            XCTAssertEqual(mac.calls, [])
            await s.registerAgain()
            XCTAssertEqual(s.step, .ready)
            mac.calls = []
        }
    }

    func testARefusedUnregisteringIsNotTheEnd() async {
        let mac = FakeMac()
        (mac.status, mac.keepsTheOldOne) = (.yes, true)
        var s = setup(mac, [.unreachable, nil])
        await s.look()
        await s.registerAgain()
        XCTAssertEqual(s.step, .ready, "it answers now, whatever macOS said")
        XCTAssertEqual(mac.calls, ["unregister", "register"])
        s = setup(mac, [.outdated, .outdated])
        await s.look()
        guard case .refusedByMac = s.step else { return XCTFail("\(s.step)") }
        s = setup(mac, [.outdated, .impostor])
        await s.look()
        XCTAssertEqual(s.step, .trouble(.impostor), "a warning is not covered up")
    }

    /// While the app is exchanged, an agent of the old one must not come back.
    func testAStoppedAgentStaysAwayUntilTheAppGoesOn() async {
        let mac = FakeMac(), s = setup(mac)
        mac.status = .yes
        await s.goOn()
        XCTAssertEqual(mac.calls, [], "it was not stopped")
        await s.look()
        XCTAssertTrue(s.worked)
        await s.stop()
        await s.look()
        await s.reach(for: .milliseconds(5), every: .milliseconds(1))
        await s.register()
        await s.registerAgain()
        XCTAssertEqual(mac.calls, ["unregister"])
        XCTAssertEqual([s.step == .looking, s.worked], [true, false])
        await s.goOn()
        XCTAssertEqual(mac.calls, ["unregister", "register"])
        XCTAssertEqual(s.step, .ready)
    }

    func testAWrongPlaceOrAMissingSignatureStopsFirst() async {
        let mac = FakeMac()
        mac.status = .yes
        var s = setup(mac, placed: false)
        await s.look()
        XCTAssertEqual(s.step, .misplaced)
        s = setup(mac, signed: false)
        await s.look()
        XCTAssertEqual(s.step, .trouble(.unsigned))
        XCTAssertEqual(mac.calls, [])
    }
}

@MainActor final class SurroundingsTests: XCTestCase {
    func testEveryWayToLeaveTheMacIsHeard() {
        let (workspace, everywhere, own) = (NotificationCenter(), NotificationCenter(), NotificationCenter())
        let mac = ThisMac(workspace: workspace, everywhere: everywhere, own: own)
        var heard = 0
        mac.onLeaving { heard += 1 }
        let all: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.willSleepNotification), (workspace, NSWorkspace.screensDidSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification), (workspace, NSWorkspace.willPowerOffNotification),
            (everywhere, .init("com.apple.screenIsLocked")), (own, NSApplication.willTerminateNotification),
        ]
        for (n, (center, name)) in all.enumerated() {
            center.post(name: name, object: nil)
            XCTAssertEqual(heard, n + 1, name.rawValue)
        }
    }
}
