import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// Things that arrive at the wrong moment: a lock, a click, a yes, a file, a closed window.
@MainActor final class LateTests: RigCase {
    /// Without Touch ID a window that starts looks at the disk afresh, and for a moment there is no vault.
    func testAnUnlockWaitsForAVaultThatIsReopened() async throws {
        let m = try await opened(), window = VaultClient(rig.transport())
        try await m.add(.login, login("One"), request: UUID())
        var rules = Rules()
        rules.touch = false
        try await m.setRules(rules)
        for op in [Op.open, .unlockEnrolling] { // whichever comes first
            await m.locked()
            let hold = Hold(rig, op)
            func look() -> Task<Void, any Error> { Task { _ = try await background { try window.look(again: true) } } }
            func unlock() -> Task<Void, any Error> { Task { try await m.unlock(.password(password)) } }
            let first = op == .open ? look() : unlock()
            await fulfillment(of: [hold.reached], timeout: 10)
            let second = op == .open ? unlock() : look()
            try await Task.sleep(for: .milliseconds(200))
            hold.release()
            try await first.value
            try await second.value
            XCTAssertEqual(m.phase, .open, "\(op)")
            m.selection = m.items.first?.id
            try await m.reveal(.secret) // it is still the vault that was opened
            XCTAssertEqual(m.revealed[.secret], "dummy-secret")
        }
    }

    /// The vault is open already, and the window is about to show it.
    func testAnUnlockWaitsForAWindowThatIsStarting() async throws {
        let m = try await opened(), late = AppModel(rig.transport()), hold = Hold(rig, .list)
        let starting = Task { await late.start() }
        await fulfillment(of: [hold.reached], timeout: 10)
        let unlocking = Task { try await late.unlock(.password(password)) }
        try await Task.sleep(for: .milliseconds(200))
        hold.release()
        await starting.value
        try await unlocking.value
        XCTAssertEqual(late.phase, .open)
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(rig.engine.count(.unlockEnrolling), 1)
    }

    private func full(_ title: String) -> Patch {
        var d = Draft()
        (d.title, d.username, d.secret, d.oneTimeCode) = (title, "me", "dummy-secret", "JBSWY3DPEHPK3PXP")
        return d.patch
    }
    private func newPassword(_ j: Job) async {
        XCTAssertEqual(j.page, .password)
        j.password = other
        await eventually { j.ready }
    }
    private func save(_ j: Job) async {
        await j.save(to: root.appending(path: "code.pdf"), draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) })
    }
    /// The agent locks after it has done `op` and before it has answered.
    private func lock(after op: Op) {
        let agent = rig.agent
        rig.engine.after.withLock {
            $0 = { done in
                guard done == op else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { agent.lock() } }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }
    private func quiet() { rig.engine.after.withLock { $0 = nil } }

    // MARK: A lock

    func testALockWhileTheFirstVaultIsMadeShowsTheLockScreen() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        let j = try XCTUnwrap(m.job)
        await newPassword(j)
        let hold = Hold(rig, .create)
        let making = Task { await j.next() }
        await fulfillment(of: [hold.reached])
        m.lock()
        hold.release()
        await making.value
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNil(m.job, "it would say that nothing was made")
        XCTAssertEqual(m.notice, "新しい保管庫ができました。新しいパスワードで開いてください。")
    }

    func testALockWhileABackupIsRestoredOnANewMacShowsTheLockScreen() async throws {
        let m = try await opened(), place = root.appending(path: "a.gluonbackup"), first = root!
        _ = try await m.backup(to: place, .password(password))
        await m.locked()
        root = first.appending(path: "second")
        defer { root = first }
        let n = AppModel(newRig().transport())
        n.readingTime = .zero
        await n.start()
        n.begin(.restore)
        let j = try XCTUnwrap(n.job)
        j.choose(place)
        j.entry.text = password
        await j.next()
        await j.next()
        await newPassword(j)
        lock(after: .restore)
        await j.next()
        quiet()
        await eventually { n.phase == .locked }
        XCTAssertNil(n.job)
    }

    func testALockDuringASaveDoesNotClaimThatNothingWasSaved() async throws {
        let m = try await opened(), unsaved = "編集中の内容は保存していません", unknown = "保存できたか確認できません。開いて中身を見てください"
        m.hasUnsaved = true
        lock(after: .add)
        try? await m.add(.login, login("old"), request: UUID())
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.notice, unknown)
        quiet()
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.map(\.title), ["old"])

        m.hasUnsaved = true
        lock(after: .edit)
        var p = Patch()
        p.title = "new"
        try? await m.edit(m.items[0], p)
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.notice, unknown)
        quiet()
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.map(\.title), ["new"])

        m.hasUnsaved = true
        await m.locked()
        XCTAssertEqual(m.notice, unsaved, "no save had begun")
    }

    func testALockDuringAChangeOfRulesOrANewKeyIsNotCalledUnsaved() async throws {
        let m = try await opened(), unknown = "保存できたか確認できません。開いて中身を見てください"
        lock(after: .makeSshKey)
        try? await m.makeSSHKey(title: "Key")
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.notice, unknown)
        quiet()
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.map(\.title), ["Key"], "it was made")

        m.hasUnsaved = true // as the sheet says
        lock(after: .setRule)
        try? await m.allow(Rule(name: "Git", allows: .signGit), for: m.items[0])
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.notice, unknown)
        quiet()
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items[0].rules.map(\.name), ["Git"], "it counts")

        m.selection = m.items[0].id
        lock(after: .removeRule)
        await m.stopAsked(m.items[0].rules[0], of: m.items[0])
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.notice, unknown)
        XCTAssertEqual(m.asking.outcome, .none, "nothing is told on the page any more")
    }

    func testALostAgentDuringASaveIsNotCalledUnsaved() async throws {
        let m = try await opened(), hold = Hold(rig, .add)
        m.hasUnsaved = true
        let patch = login("one")
        let adding = Task { try? await m.add(.login, patch, request: UUID()) }
        await fulfillment(of: [hold.reached])
        rig.dropConnections()
        await eventually { m.phase != .open }
        XCTAssertEqual(m.notice, "保存できたか確認できません。開いて中身を見てください")
        hold.release()
        await adding.value
    }

    /// The vault has the new code by then, and the file may be the only place where it is.
    func testALockWhileTheVaultTakesACodeKeepsItsFile() async throws {
        for op in [Op.confirmRecovery, .rotate] {
            let m = try await opened(), place = root.appending(path: "code.pdf")
            m.begin(op == .rotate ? .rotation : .recovery)
            let j = try XCTUnwrap(m.job)
            j.entry.text = password
            await j.next()
            if op == .rotate {
                await newPassword(j)
                await j.next()
            }
            lock(after: op)
            await save(j)
            if op == .rotate { await j.next() }
            quiet()
            await eventually { m.phase == .locked && m.unfinished == nil }
            XCTAssertNotNil(m.notice)
            let code = try XCTUnwrap(RecoveryPage.code(in: Data(contentsOf: place)), "\(op)")
            try await m.unlock(.recoveryCode(code))
            try FileManager.default.removeItem(at: root)
        }
    }

    func testALockTellsWhatBecameOfAnImport() async throws {
        let m = try await opened(), file = root.appending(path: "x.1pux"), left = "書き出したファイルは、まだ残っています。暗号化されていないので、消してください。"
        try export(1, to: file)
        m.begin(.importing)
        var j = try XCTUnwrap(m.job)
        await j.readExport(file)
        XCTAssertEqual(j.preview?.items.map(\.title), ["Example 0"])
        XCTAssertFalse(j.ready, "nothing is chosen for the owner")
        j.chosen = [0]
        lock(after: .commitImport)
        await j.next()
        quiet()
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.notice, "取り込みが終わったか確認できません。もう一度取り込む前に、開いて中身を見てください。" + left)

        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.count, 1)
        m.begin(.importing)
        j = try XCTUnwrap(m.job)
        await j.readExport(file)
        j.chosen = [0]
        await j.next()
        XCTAssertEqual(j.page, .done)
        await m.locked()
        XCTAssertEqual(m.notice, left)
    }

    func testALockEmptiesAJobThatSomethingStillHolds() async throws {
        let m = try await opened(), place = root.appending(path: "a.gluonbackup")
        let j = Job(.backup, m) // of the sheet, whose panel for a place is open
        j.entry.text = password
        await m.locked()
        XCTAssertEqual(j.entry.text, "")
        XCTAssertFalse(j.ready)
        try await m.unlock(.password(password))
        j.entry.text = password
        await j.backUp(to: place)
        XCTAssertFalse(FileManager.default.fileExists(atPath: place.path))
    }

    func testOnlyAVaultCanBeLocked() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        XCTAssertFalse(m.canLock, "it would only throw away what was typed")
        try await m.create(password: password)
        XCTAssertTrue(m.canLock)
        await m.locked()
        XCTAssertTrue(m.canLock)
    }

    // MARK: A click

    /// The button of the last page stands where the one before it stood.
    func testASecondClickDoesNotReplaceTheKeys() async throws {
        let m = try await opened()
        m.readingTime = .milliseconds(700)
        m.begin(.rotation)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        await newPassword(j)
        await j.next()
        await save(j)
        await j.next()
        XCTAssertEqual([j.page == .last, j.ready], [true, false])
        XCTAssertEqual(rig.engine.count(.rotate), 0)
        await eventually { j.ready }
        await j.next()
        XCTAssertEqual(rig.engine.count(.rotate), 1)
    }

    func testASecondClickDoesNotRescue() async throws {
        let m = try await opened()
        try await m.add(.login, login("one"), request: UUID())
        await m.locked()
        try loseTheNote()
        try? await m.unlock(.password(password))
        m.readingTime = .milliseconds(700)
        let all = try await m.rescuable(), j = Job(.rescue, m)
        j.entry.text = password
        await j.examine(all[0])
        await j.next()
        await j.next()
        XCTAssertEqual(j.page, .password, "which is empty, so a second click finds nothing to do")
        XCTAssertEqual(rig.engine.count(.rescue), 0)
    }

    // MARK: A yes

    func testACodeIsOfTheMomentOfTheYes() async throws {
        let time = Mutex(Date(timeIntervalSince1970: 1_000_000_035)) // 15 s left
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let m = AppModel(newRig(time: clock).transport(), now: { clock() })
        await m.start()
        try await m.create(password: password)
        try await m.add(.login, full("a"), request: UUID())
        rig.touch.meanwhile = { time.withLock { $0 += 25 } }
        await m.copyCodeAsked()
        let copied = rig.clipboard.text
        rig.touch.meanwhile = nil
        _ = try await m.copyCode()
        XCTAssertEqual(copied, rig.clipboard.text, "not the one that is over")

        time.withLock { $0 = Date(timeIntervalSince1970: 1_000_000_065) }
        rig.touch.meanwhile = { time.withLock { $0 += 25 } }
        await m.showCodeAsked()
        XCTAssertEqual(m.code?.until, Date(timeIntervalSince1970: 1_000_000_110))
    }

    func testAQuestionOfOursIsNotAnotherApp() async throws {
        let m = try await opened()
        try await m.add(.login, full("a"), request: UUID())
        await m.copyAsked(.secret)
        rig.touch.meanwhile = { m.left() }
        await m.showAsked(.secret)
        m.cameBack()
        XCTAssertEqual(m.main, .copy(.secret))
        let sheet = m.newAsking()
        await sheet(refused: "") {
            m.left()
            return nil
        }
        m.cameBack()
        XCTAssertEqual(m.main, .copy(.secret), "nor is one of a sheet")
        rig.touch.meanwhile = nil
        m.left()
        m.cameBack()
        XCTAssertEqual(m.main, .copyCode)
    }

    func testADeleteLeavesANewSelectionAlone() async throws {
        let m = try await opened()
        for t in ["a", "b", "c", "d"] { try await m.add(.login, login(t), request: UUID()) }
        let (a, d) = (m.items[0], m.items[3]), hold = Hold(rig, .delete)
        m.selection = a.id
        let deleting = Task { await m.deleteAsked(a) }
        await fulfillment(of: [hold.reached])
        m.selection = d.id
        hold.release()
        await deleting.value
        await eventually { m.items.count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(m.selection, d.id)
    }

    // MARK: A closed window

    func testNothingSecretArrivesInAClosedWindow() async throws {
        let m = try await opened()
        try await m.add(.login, full("a"), request: UUID())
        rig.touch.meanwhile = { m.windowClosed() }
        await m.showAsked(.secret)
        await m.showCodeAsked()
        XCTAssertTrue(m.revealed.isEmpty)
        XCTAssertNil(m.code)
        // Also not when the yes had gone through already.
        rig.touch.meanwhile = nil
        let hold = Hold(rig, .reveal)
        let showing = Task { await m.showAsked(.secret) }
        await fulfillment(of: [hold.reached])
        m.windowClosed()
        hold.release()
        await showing.value
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(m.revealed.isEmpty)
    }

    func testACodeWaitsForSomebodyToLook() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job), hold = Hold(rig, .prepareRecovery)
        j.entry.text = password
        let preparing = Task { await j.next() }
        await fulfillment(of: [hold.reached])
        m.windowClosed()
        hold.release()
        await preparing.value
        XCTAssertEqual(j.page, .save)
        XCTAssertNil(j.shown, "shown when it is asked for")
        await j.show()
        XCTAssertNotNil(j.shown)
    }

    // MARK: A file

    func testOnlyTheFileThatWasCheckedIsRestored() async throws {
        let m = try await opened(), a = root.appending(path: "a.gluonbackup"), b = root.appending(path: "b.gluonbackup")
        _ = try await m.backup(to: b, .password(password)) // empty
        try await m.add(.login, login("one"), request: UUID())
        _ = try await m.backup(to: a, .password(password))
        m.lockToRestore()
        let j = try XCTUnwrap(m.job)
        j.choose(a)
        j.entry.text = password
        await j.next()
        XCTAssertEqual(j.report?.items, 1)
        j.choose(b) // from a panel that was still open
        XCTAssertEqual(j.file, a)
        // And another file gets its name.
        try FileManager.default.removeItem(at: a)
        try FileManager.default.copyItem(at: b, to: a)
        await j.next()
        await newPassword(j)
        await j.next()
        await eventually { m.phase == .open }
        XCTAssertEqual(m.items.map(\.title), ["one"])
    }
}

/// What the owner reads: names that can be read.
@MainActor final class WordingTests: RigCase {
    func testNamesAreShownWithoutWhatNobodySees() async throws {
        let m = try await opened(), long = String(repeating: "長", count: 200)
        let titles = ["\u{200B}\u{200B}", "   ", "a\u{202E}gpj.exe\u{202C}", "one\ntwo", long]
        for t in titles { try await m.add(.login, login(t), request: UUID()) }
        func item(_ title: String) throws -> Item { try XCTUnwrap(m.items.first { $0.title == title }, "stored as it was") }
        XCTAssertEqual(try titles.map { try item($0).name }, ["名前なし", "名前なし", "agpj.exe", "onetwo", long])
        XCTAssertEqual(try item(long).shortName, String(repeating: "長", count: 59) + "…")
        XCTAssertFalse(try item(titles[2]).spoken.unicodeScalars.contains("\u{202E}"))
        XCTAssertEqual(Site(url: "https://例え.example/\u{202E}moc").parts.host, "https://例え.example/moc")
    }

    func testSearchIsWorkedOutOnceForEachChange() async throws {
        let m = try await opened()
        for t in ["Bank", "Mail", "Bakery"] { try await m.add(.login, login(t), request: UUID()) }
        XCTAssertEqual(m.shown.map(\.title), ["Bakery", "Bank", "Mail"])
        m.search = "ba"
        XCTAssertEqual(m.shown.map(\.title), ["Bakery", "Bank"])
        var p = Patch()
        p.title = "Post"
        try await m.edit(XCTUnwrap(m.items.first { $0.title == "Bank" }), p)
        XCTAssertEqual(m.shown.map(\.title), ["Bakery"], "also when the list changes")
        m.lock()
        XCTAssertTrue(m.shown.isEmpty)

        let many = (0..<1000).map { Item(id: Data("\($0)".utf8), revision: Data(), kind: .login, title: "item \($0)", username: "user\($0)@example.com", sites: [Site(url: "https://\($0).example.com")], hasSecret: true, hasNotes: false, hasCode: false, fields: [], passkeys: [], damaged: false) }
        let index = Index(many), time = ContinuousClock().measure { XCTAssertEqual(index.found("item 99").count, 19) }
        XCTAssertLessThan(time, .milliseconds(200), "in a build that is not optimised")
    }
}

/// An export of 1Password with that many items.
func export(_ items: Int, to file: URL) throws {
    let folder = file.deletingPathExtension()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let all = (0..<items).map { i in
        ["uuid": "i\(i)", "favIndex": 0, "createdAt": 1, "updatedAt": 1, "state": "active", "categoryUuid": "001",
         "overview": ["title": "Example \(i)", "url": "https://example.com"],
         "details": ["loginFields": [["value": "me", "id": "", "name": "username", "fieldType": "T", "designation": "username"],
                                     ["value": "dummy-secret", "id": "", "name": "password", "fieldType": "P", "designation": "password"]]]] as [String: Any]
    }
    let account: [String: Any] = ["accountName": "d", "name": "d", "avatar": "", "email": "d@example.com", "uuid": "A", "domain": "https://my.1password.com/"]
    let vault: [String: Any] = ["attrs": ["uuid": "v", "desc": "", "avatar": "", "name": "P", "type": "P"], "items": all]
    let write = { (what: [String: Any], name: String) in try JSONSerialization.data(withJSONObject: what).write(to: folder.appending(path: name)) }
    try write(["version": 3, "description": "1Password Unencrypted Export", "createdAt": 1], "export.attributes")
    try write(["accounts": [["attrs": account, "vaults": [vault]]]], "export.data")
    let zip = Process()
    (zip.executableURL, zip.currentDirectoryURL) = (URL(filePath: "/usr/bin/zip"), folder)
    zip.arguments = ["-q", file.path, "export.attributes", "export.data"]
    try zip.run()
    zip.waitUntilExit()
}
