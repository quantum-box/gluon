import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

@MainActor final class JobTests: RigCase {
    private func fresh() async -> AppModel {
        let m = AppModel(newRig().transport())
        m.readingTime = .zero
        await m.start()
        return m
    }
    /// Through the pages of the new password, as somebody who writes well.
    private func newPassword(_ j: Job, _ text: String = other) async throws {
        XCTAssertEqual(j.page, .words)
        XCTAssertEqual(j.words.count, 6)
        j.own = text
        await eventually { j.strong }
        await j.next()
        XCTAssertEqual(j.page, .typeWords)
        j.typed = text
        await j.next()
    }

    func testTheFirstRunEndsInAnOpenVault() async throws {
        let m = await fresh()
        let j = try XCTUnwrap(m.job)
        XCTAssertEqual([j.kind == .firstRun, j.page == .about, j.onPaper], [true, true, false])
        await j.next()
        XCTAssertEqual(j.page, .words)
        let words = j.words
        await j.next()
        j.typed = "wrong"
        await j.next()
        XCTAssertEqual(j.page, .typeWords)
        XCTAssertTrue(try XCTUnwrap(j.problem).detail.hasPrefix("1語目"))
        await j.back()
        XCTAssertEqual(j.words, words, "the paper stays right")
        XCTAssertEqual(j.typed, "")
        await j.next()
        j.typed = words.joined(separator: "-")
        await j.next()
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(m.phase, .open)
        XCTAssertTrue(m.job === j, "its last page is still to be read")
        j.stop()
        XCTAssertNil(m.job)
        await m.locked()
        try await m.unlock(.password(words.joined(separator: "-")))
    }

    func testTheFirstDifferenceIsNamed() {
        let words = ["dummy", "yo-yo", "orbit", "candle", "river", "tunnel"], all = words.joined(separator: "-")
        XCTAssertEqual(Job.wrongWord(in: all.replacingOccurrences(of: "orbit", with: "orbti"), of: words), 3)
        XCTAssertEqual(Job.wrongWord(in: all + "x", of: words), 6)
        XCTAssertEqual(Job.wrongWord(in: "dummy-yo", of: words), 2)
        let code = "VLT1-AAAAA-BBBBB-CC0C1"
        XCTAssertNil(Job.wrongGroup(in: "vlt1 aaaaa bbbbb ccocl", of: code))
        XCTAssertEqual(Job.wrongGroup(in: "VLT2-AAAAA-BBBBB-CC0C1", of: code), 0)
        XCTAssertEqual(Job.wrongGroup(in: "VLT1-AAAAA-BBXBB-CC0C1", of: code), 2)
        XCTAssertEqual(Job.wrongGroup(in: "VLT1-AAAAA-BBBBB", of: code), 3)
    }

    func testARecoveryCodeIsRegisteredOnlyAfterItWasTyped() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = "wrong"
        await j.next()
        XCTAssertEqual(j.page, .credential)
        XCTAssertEqual(j.entry.text, "", "a wrong password does not stay")
        XCTAssertNotNil(j.problem)
        j.entry.text = password
        await j.next()
        XCTAssertEqual(j.page, .code)
        XCTAssertEqual(Job.groups(of: j.code).count, 12)
        XCTAssertTrue(j.onPaper)
        await j.next()
        j.typed = String(j.code.dropLast()) + "?"
        await j.next()
        XCTAssertEqual(j.page, .typeCode)
        XCTAssertTrue(try XCTUnwrap(j.problem).detail.hasPrefix("12番"))
        XCTAssertEqual(rig.engine.count(.confirmRecovery), 0)
        let code = j.code
        j.typed = code.lowercased()
        await j.next()
        XCTAssertEqual(j.page, .done)
        await m.locked()
        try await m.unlock(.recoveryCode(code))
        XCTAssertTrue(m.openedByCode)
    }

    func testReplacingTheKeysEndsLockedAndSaysWhatToKeep() async throws {
        let m = try await opened()
        m.begin(.rotation)
        let j = try XCTUnwrap(m.job)
        await j.next()
        j.entry.text = password
        await j.next()
        let code = j.code
        await j.next()
        j.typed = code
        await j.next()
        j.own = password
        await eventually { j.strong }
        XCTAssertTrue(j.isSameAsNow && !j.ready, "a stolen password would open the new vault too")
        try await newPassword(j)
        XCTAssertEqual(j.page, .last)
        XCTAssertEqual(rig.engine.count(.rotate), 0)
        await j.next()
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNil(m.job)
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("確かめてから、前のバックアップと古い紙を捨ててください"))
        await assertThrows(.unlockFailed) { try await m.unlock(.password(password)) }
        try await m.unlock(.password(other))
    }

    func testALockTakesAJobAwayAndTellsAboutThePaper() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        await m.locked()
        XCTAssertNil(m.job)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(m.notice, "ロックしたので、途中の作業をやめました。さっき書いた紙は使えません。前の紙は使えます。")
        try await m.unlock(.password(password))
    }

    func testAnotherJobDoesNotPushAwayOneWithPaper() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        m.begin(.importing)
        XCTAssertTrue(m.job === j)
        j.stop()
        XCTAssertNil(m.job)
        XCTAssertEqual(m.phase, .open)
    }

    func testABackupIsMadeCheckedAndRestoredInPlaceOfALockedVault() async throws {
        let m = try await opened(), place = root.appending(path: "a.gluonbackup")
        try await m.add(.login, login("one"), request: UUID())
        let b = Job(.backup, m)
        b.entry.text = password
        await b.backUp(to: place)
        XCTAssertEqual(b.report?.items, 1)
        b.entry.text = password
        let v = Job(.verify, m)
        v.choose(place)
        v.entry.text = password
        await v.next()
        XCTAssertEqual(v.report?.items, 1)
        let again = Job(.backup, m)
        again.entry.text = password
        await again.backUp(to: place)
        XCTAssertEqual(again.problem?.title, "同じ名前のファイルがあります")

        m.lockToRestore()
        let j = try XCTUnwrap(m.job)
        XCTAssertTrue(j.hadVault)
        j.choose(place)
        j.entry.text = password
        await j.next()
        XCTAssertEqual(j.page, .found)
        await j.next()
        try await newPassword(j)
        XCTAssertEqual(j.page, .last)
        rig.touch.owner = .no
        await j.next()
        XCTAssertEqual(j.asking.outcome, .refused("取り消しました。何も変えていません"))
        XCTAssertEqual(j.page, .last)
        rig.touch.owner = .yes
        await j.next()
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(m.items.map(\.title), ["one"])
        await m.locked()
        try await m.unlock(.password(other))
    }

    func testStartingOverNeedsTheTickAndTheOwner() async throws {
        let m = try await opened()
        await m.locked()
        m.begin(.startOver)
        let j = try XCTUnwrap(m.job)
        await j.next()
        XCTAssertEqual(j.page, .about)
        j.understood = true
        await j.next()
        let asked = rig.touch.texts.count
        try await newPassword(j)
        XCTAssertEqual(rig.touch.texts.count, asked + 1)
        XCTAssertEqual(m.phase, .open)
        XCTAssertNil(m.job)
    }

    func testAStoppedVaultIsReadBeforeAnythingChanges() async throws {
        let m = try await opened()
        try await m.add(.login, login("one"), request: UUID())
        await m.locked()
        try loseTheNote()
        await assertThrows(.anchorMissing) { try await m.unlock(.password(password)) }
        let found = try await m.rescuable()
        let j = Job(.rescue, m)
        j.entry.text = "wrong"
        await j.examine(found[0])
        XCTAssertNil(m.job)
        XCTAssertNotNil(j.problem)
        j.entry.text = password
        await j.examine(found[0])
        XCTAssertTrue(m.job === j, "\(String(describing: j.problem)) \(m.phase)")
        XCTAssertEqual(j.found?.items, 1)
        await j.next()
        try await newPassword(j)
        await j.next()
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(m.items.map(\.title), ["one"])
    }

    /// The window is closed over a page that shows the words.
    func testNothingIsShownWhenTheWindowComesBack() async throws {
        let m = await fresh(), j = try XCTUnwrap(m.job)
        await j.next()
        m.windowClosed()
        XCTAssertEqual(j.page, .typeWords)
        XCTAssertFalse(j.words.isEmpty)
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        await m.follow(setup)
        XCTAssertTrue(m.job === j, "a new window goes on with the same paper")
        XCTAssertNil(m.notice)
    }

    func testTheFirstRunWaitsForThePermissionAndGoesOnByItself() async throws {
        final class Mac: Registration {
            var status = Registered.no
            var opened = 0
            func register() throws { status = .waiting }
            func unregister() async throws {}
            func openSettings() { opened += 1 }
        }
        let mac = Mac(), m = AppModel(newRig().transport())
        let setup = AgentSetup(mac, signed: true, placed: true, greet: {})
        await setup.look()
        await m.follow(setup)
        let j = try XCTUnwrap(m.job)
        await j.next()
        XCTAssertEqual(j.page, .allow)
        await setup.allow()
        XCTAssertEqual([setup.step == .approval, mac.opened == 1], [true, true])
        mac.status = .yes
        await setup.waitForApproval(every: .milliseconds(1))
        await m.follow(setup)
        await eventually { j.page == .words && !j.words.isEmpty }
        XCTAssertTrue(m.job === j)
    }

    /// macOS starts it again, so nothing is said if that is quick.
    func testAnAgentThatComesBackIsFoundAgain() async throws {
        let m = try await opened(), setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        rig.dropConnections()
        await eventually { m.losses == 1 }
        XCTAssertEqual(m.items, [])
        XCTAssertEqual(m.trouble, .unreachable)
        await m.reconnect(setup)
        XCTAssertNil(m.trouble)
        XCTAssertNotEqual(m.phase, .starting)
    }
}

@MainActor final class RulesTests: RigCase {
    func testOnlyLooserRulesAskTheOwner() async throws {
        let m = try await opened()
        await m.refreshRules()
        var r = try XCTUnwrap(m.rules)
        XCTAssertEqual(r, Rules())
        let asked = rig.touch.texts.count
        (r.idleMinutes, r.touch, r.menuBar) = (2, false, false)
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.count, asked)
        XCTAssertEqual(rig.agent.rules, r)
        XCTAssertEqual(rig.kept.all, [r])

        rig.touch.owner = .no
        for change in [{ $0.idleMinutes = 3 }, { $0.touch = true }] as [(inout Rules) -> Void] {
            var looser = r
            change(&looser)
            await assertThrows(.notConfirmed) { try await m.setRules(looser) }
            XCTAssertEqual(rig.agent.rules, r)
        }
        rig.touch.owner = .yes
        r.idleMinutes = 5
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、使わないときのロックを2分から5分に変更")
        XCTAssertEqual(m.rules, r)
    }

    func testNoRuleLocksLaterThanTheLimit() async throws {
        let m = try await opened()
        for minutes in [0, 11, 1000] {
            var r = Rules()
            r.idleMinutes = minutes
            await assertThrows(.badRequest) { try await m.setRules(r) }
        }
        XCTAssertEqual(Rules(stored: ["idleMinutes": 500, "touch": "no", "menuBar": false]).idleMinutes, 10)
        XCTAssertFalse(Rules(stored: ["menuBar": false]).menuBar)
        XCTAssertEqual(Rules(stored: Rules().stored), Rules())
    }

    func testAShorterTimeCounts() async throws {
        let m = try await opened()
        var r = Rules()
        r.idleMinutes = 1
        try await m.setRules(r)
        rig.clock.advance(.seconds(59))
        rig.around.idle = .seconds(59)
        rig.agent.check()
        XCTAssertTrue(rig.agent.isOpen)
        rig.clock.advance(.seconds(2))
        rig.around.idle = .seconds(61)
        rig.agent.check()
        XCTAssertFalse(rig.agent.isOpen)
    }

    func testALateYesDoesNotLoosenARule() async throws {
        let m = try await opened(), window = VaultClient(rig.transport())
        var strict = Rules(), loose = Rules()
        (strict.idleMinutes, loose.idleMinutes) = (1, 5)
        try await m.setRules(strict)
        let agent = rig.agent
        rig.touch.answersLate = true
        rig.touch.meanwhile = { agent.lock() }
        await assertThrows(.notConfirmed, "locked") { try await m.setRules(loose) }
        XCTAssertEqual(agent.rules, strict)
        // The gate drops these answers too, so the agent's own look is reached only from here on.
        let caller = Caller()
        agent.joined(caller)
        func ask() async -> Int32 {
            var bytes = [UInt8]()
            Value.list([.number(5), .flag(true), .flag(true)]).write(to: &bytes)
            return await agent.answer(AgentOp.setRules.rawValue, Data(bytes), nil, from: caller).0
        }
        rig.touch.meanwhile = { try await background { try window.setRules(Rules(minutes: 1, touch: false, menuBar: true)) } }
        let code = await ask()
        XCTAssertEqual(code, Failure.notConfirmed.rawValue, "it was a yes to a change of something else")
        XCTAssertFalse(agent.rules.touch)
        XCTAssertEqual(agent.rules.idleMinutes, 1)
        rig.touch.meanwhile = nil
        let again = await ask()
        XCTAssertEqual([again, Int32(agent.rules.idleMinutes)], [0, 5])
    }

    /// While something is copied onto paper, only the agent's own limit counts, and only as long as that window
    /// and that unlocking last.
    func testPaperGivesTimeOnlyWhileItIsThere() async throws {
        let m = try await opened(), agent = rig.agent
        var r = Rules()
        r.idleMinutes = 1
        try await m.setRules(r)
        let page = Caller()
        func paper(_ on: Bool = true) async {
            var bytes = [UInt8]()
            Value.list([.flag(on)]).write(to: &bytes)
            let code = await agent.answer(AgentOp.paper.rawValue, Data(bytes), nil, from: page).0
            XCTAssertEqual(code, 0)
        }
        func isOpen(after idle: Duration) -> Bool {
            rig.around.idle = idle
            agent.check()
            rig.around.idle = .zero
            return agent.isOpen
        }
        agent.joined(page)
        await paper()
        XCTAssertTrue(isOpen(after: .seconds(120)), "somebody is writing")
        XCTAssertFalse(isOpen(after: .seconds(600)), "but not for ever")

        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        XCTAssertFalse(isOpen(after: .seconds(120)), "the paper was worth nothing after the lock")

        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        await paper()
        agent.left(page.id)
        XCTAssertFalse(isOpen(after: .seconds(120)), "the window has gone")
    }

    func testWithoutTouchIDOnlyThePasswordOpens() async throws {
        let m = try await opened()
        await m.locked()
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        XCTAssertFalse(m.touchLater)
        var r = Rules()
        r.touch = false
        try await m.setRules(r)
        await m.refreshTouchID()
        XCTAssertFalse(m.touchID)
        XCTAssertFalse(m.touchLater, "it is not wanted")
        try await m.unlock(.password(password))
        await m.locked()
        await m.refreshTouchID()
        XCTAssertFalse(m.touchID)
        r.touch = true
        try await m.setRules(r)
        await m.refreshTouchID()
        XCTAssertTrue(m.touchLater)
    }
}

@MainActor final class MenuBarTests: RigCase {
    private final class FakeWindow: WindowApp {
        var running = true
        var calls: [String] = []
        func open(settings: Bool) { calls.append(settings ? "settings" : "open") }
        func quit() { calls.append("quit"); running = false }
    }
    private func titles(_ bar: MenuBar) -> [String] {
        bar.menuNeedsUpdate(bar.menu)
        return bar.menu.items.filter { !$0.isSeparatorItem }.map(\.title)
    }
    private func press(_ title: String, _ bar: MenuBar) {
        _ = NSApplication.shared // or a menu does nothing, when no test before this one made it
        bar.menuNeedsUpdate(bar.menu)
        bar.menu.performActionForItem(at: bar.menu.indexOfItem(withTitle: title))
    }

    func testItTellsTheStateAndNothingStored() async throws {
        let m = try await opened(), window = FakeWindow(), bar = MenuBar(rig.agent, window)
        try await m.add(.login, login("Example Mail"), request: UUID())
        XCTAssertEqual(titles(bar), ["ダミー専用", "開いています", "Gluonを開く", "今すぐロック", "設定…", "Gluonを終了（ロックしません）", "ロックして終了"])
        press("今すぐロック", bar)
        XCTAssertFalse(rig.agent.isOpen)
        await eventually { m.phase == .locked }
        XCTAssertEqual(titles(bar), ["ダミー専用", "ロック中", "Gluonを開く", "設定…", "Gluonを終了"])
        window.running = false
        XCTAssertEqual(titles(bar), ["ダミー専用", "ロック中", "Gluonを開く", "設定…"])
    }

    func testItTellsInTimeThatTheSignatureRunsOut() async throws {
        let m = try await opened(), window = FakeWindow()
        func told(_ days: Double) -> [String] { titles(MenuBar(rig.agent, window, runout: Runout(.now + days * 86400))).filter { $0.contains("期限") } }
        XCTAssertEqual(told(31), [])
        XCTAssertEqual(told(29), ["Gluonの署名の期限が近づいています…"])
        XCTAssertEqual(told(-1), ["Gluonの署名の期限が切れました…"])
        press("Gluonの署名の期限が切れました…", MenuBar(rig.agent, window, runout: Runout(.now)))
        await eventually { m.wantsSettings }
    }

    func testItActsOnTheWindow() async throws {
        let m = try await opened(), window = FakeWindow(), bar = MenuBar(rig.agent, window)
        press("Gluonを開く", bar)
        press("設定…", bar)
        await eventually { m.wantsSettings }
        press("ロックして終了", bar)
        XCTAssertFalse(rig.agent.isOpen)
        press("設定…", bar)
        XCTAssertEqual(window.calls, ["open", "open", "quit", "settings"], "one that is not running is started for its settings")
    }

    func testItHearsEveryChange() async throws {
        var heard = 0
        let m = try await opened()
        rig.agent.changed = { heard += 1 }
        await m.locked()
        XCTAssertEqual(heard, 1)
        try await m.unlock(.password(password))
        XCTAssertEqual(heard, 2)
    }
}

@MainActor final class ChromePageTests: XCTestCase {
    func testItWritesOneFileOnlyWhenAskedAndTakesItBack() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "Gluon.app"), chrome = root.appending(path: "Chrome")
        let setup = ChromeSetup(app: app, chrome: chrome), page = ChromePage(setup)
        page.install()
        XCTAssertNotNil(page.problem)
        XCTAssertFalse(files.fileExists(atPath: chrome.path), "Chrome was never there")
        try files.createDirectory(at: chrome, withIntermediateDirectories: true)
        try files.createDirectory(at: app.appending(path: "Contents/Helpers"), withIntermediateDirectories: true)
        try Data().write(to: app.appending(path: "Contents/Helpers/gluon-chrome-host"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appending(path: "Contents/Helpers/gluon-chrome-host").path)
        page.look()
        XCTAssertEqual(page.state, .none)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: chrome.path), [])
        page.install()
        XCTAssertNil(page.problem)
        XCTAssertEqual(page.state, .ours)
        XCTAssertEqual(try String(contentsOf: setup.file, encoding: .utf8), page.contents, "what was shown is what is written")
        let beside = setup.file.deletingLastPathComponent().appending(path: "another.json")
        try Data().write(to: beside)
        try Data("{}".utf8).write(to: setup.file)
        page.look()
        XCTAssertEqual(page.state, .other)
        page.remove()
        XCTAssertEqual(page.state, .none)
        XCTAssertTrue(files.fileExists(atPath: beside.path))
    }
}
