import AppKit
import SwiftUI
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// What the window does every day, with the real vault behind it.
@MainActor final class DailyTests: RigCase {
    private var time = Date()
    private func openedWithTime() async throws -> AppModel {
        let m = AppModel(newRig().transport(), now: { [unowned self] in time })
        await m.start()
        try await m.create(password: password)
        return m
    }
    private func full(_ title: String, code: Bool = true, notes: String = "") -> Patch {
        var d = Draft()
        (d.title, d.username, d.secret, d.notes) = (title, "me", "dummy-secret", notes)
        if code { d.oneTimeCode = "JBSWY3DPEHPK3PXP" }
        return d.patch
    }

    func testSearchPutsTheLikeliestFirstAndSelectsIt() async throws {
        let m = try await opened()
        for t in ["My Example", "Preexample", "Example Mail", "サーバー", "Café"] { try await m.add(.login, login(t), request: UUID()) }
        try await m.add(.note, login("旅行"), request: UUID())
        m.search = "example"
        XCTAssertEqual(m.shown.map(\.title), ["Example Mail", "My Example", "Preexample"])
        XCTAssertEqual(m.selected?.title, "Example Mail")
        for (typed, title) in [("さーばー", "サーバー"), ("ｃａｆｅ", "Café"), ("メモ", "旅行"), ("mail exa", "Example Mail")] {
            m.search = typed
            XCTAssertEqual(m.shown.map(\.title), [title], typed)
        }
        m.search = "zzz"
        XCTAssertNil(m.selected)
        XCTAssertNil(m.main)
    }

    func testArrowsMoveAndStopAtTheEnds() async throws {
        let m = try await opened()
        for t in ["a", "b"] { try await m.add(.login, login(t), request: UUID()) }
        m.selection = nil
        m.move(by: 1)
        XCTAssertEqual(m.selected?.title, "a")
        m.move(by: 1); m.move(by: 1)
        XCTAssertEqual(m.selected?.title, "b")
        m.move(by: -1); m.move(by: -1)
        XCTAssertEqual(m.selected?.title, "a")
    }

    func testReturnCopiesTheCodeOnlyAfterTheOwnerCameBack() async throws {
        let m = try await openedWithTime()
        try await m.add(.login, full("other"), request: UUID())
        let elsewhere = m.selection
        try await m.add(.login, full("site"), request: UUID())
        let here = m.selection
        func copied() async {
            (m.selection, time) = (here, Date())
            await m.copyAsked(.secret)
        }
        m.left(); m.cameBack() // for the question, before anything was copied
        XCTAssertEqual(m.main, .copy(.secret))
        await copied()
        XCTAssertEqual(m.main, .copy(.secret))
        await m.doMain() // twice does no harm
        XCTAssertEqual(rig.clipboard.text, "dummy-secret")
        m.cameBack() // without having left
        XCTAssertEqual(m.main, .copy(.secret))
        m.left()
        XCTAssertEqual(m.main, .copy(.secret))
        m.cameBack()
        XCTAssertEqual(m.main, .copyCode)
        XCTAssertEqual(m.asking.outcome, .done("パスワードはコピー済みです。次はコードです"))
        await m.doMain()
        XCTAssertEqual(rig.clipboard.text?.count, 6)
        XCTAssertNil(m.code, "copying does not show it")
        XCTAssertEqual(m.main, .copy(.secret))

        let ends: [(String, () -> Void)] = [
            ("selection", { m.selection = elsewhere; m.selection = here }), ("search", { m.search = "si" }),
            ("time", { self.time += 61 }), ("username", { m.plainCopied("ユーザー名") }),
        ]
        for (name, end) in ends {
            m.search = ""
            await copied()
            m.left(); m.cameBack()
            XCTAssertEqual(m.main, .copyCode, name)
            end()
            XCTAssertEqual(m.main, .copy(.secret), name)
        }
        m.search = ""
        await copied()
        await m.locked()
        XCTAssertNil(m.copied)
    }

    func testANoteIsShownBeforeItIsCopied() async throws {
        let m = try await opened()
        try await m.add(.note, full("note", code: false, notes: "text"), request: UUID())
        XCTAssertEqual(m.main, .show(.notes))
        await m.doMain()
        XCTAssertEqual(m.revealed[.notes], "text")
        XCTAssertEqual(m.main, .copy(.notes))
        await m.toggleMainSecret()
        XCTAssertNil(m.revealed[.notes])
    }

    func testANoSaysWhatDidNotHappen() async throws {
        let m = try await opened()
        try await m.add(.login, full("site"), request: UUID())
        rig.touch.owner = .no
        await m.copyAsked(.secret)
        XCTAssertEqual(m.asking.outcome, .refused("取り消しました。何もコピーしていません"))
        XCTAssertNil(m.copied)
        await m.showAsked(.secret)
        XCTAssertEqual(m.asking.outcome, .refused("取り消しました。何も表示していません"))
        XCTAssertTrue(m.revealed.isEmpty)
        await m.showCodeAsked()
        XCTAssertNil(m.code)
        await m.copyAsked(.secret)
        XCTAssertEqual(m.asking.outcome, .failed("続けて3回取り消したので、5分間は受け付けません。5分待ってから、もう一度押してください"))
        XCTAssertNil(rig.clipboard.text)
    }

    func testStoppingTakesTheQuestionBack() async throws {
        let m = try await opened()
        try await m.add(.login, full("site"), request: UUID())
        rig.touch.owner = .silent
        let asked = Task { await m.copyAsked(.secret) }
        await eventually { !rig.touch.texts.isEmpty }
        XCTAssertTrue(m.asking.waiting)
        m.asking.stop()
        await asked.value
        XCTAssertEqual(rig.touch.cancelled, 1)
        XCTAssertEqual(m.asking.outcome, .refused("取り消しました。何もコピーしていません"))
        XCTAssertNil(rig.clipboard.text)
        rig.touch.owner = .yes
        await m.copyAsked(.secret)
        XCTAssertEqual(rig.clipboard.text, "dummy-secret")
    }

    func testAnotherSelectionStopsTheWaitAndTellsNothing() async throws {
        let m = try await opened()
        try await m.add(.login, full("a"), request: UUID())
        try await m.add(.login, full("b"), request: UUID())
        rig.touch.owner = .silent
        let asked = Task { await m.showAsked(.secret) }
        await eventually { !rig.touch.texts.isEmpty }
        m.move(by: -1)
        XCTAssertEqual(m.asking.outcome, .none)
        await asked.value
        XCTAssertEqual(rig.touch.cancelled, 1)
        XCTAssertEqual(m.asking.outcome, .none)
        XCTAssertTrue(m.revealed.isEmpty)
    }

    /// The window may only take back its own question.
    func testNobodyTakesBackAnothersQuestion() async throws {
        let m = try await opened()
        try await m.add(.login, full("a"), request: UUID())
        rig.touch.owner = .silent
        let asked = Task { await m.copyAsked(.secret) }
        await eventually { !rig.touch.texts.isEmpty }
        let other = VaultClient(rig.transport())
        try await background { try other.withdraw() }
        XCTAssertEqual(rig.touch.cancelled, 0)
        XCTAssertTrue(m.asking.waiting)
        m.asking.stop()
        await asked.value
    }

    func testALockForgetsWhatWasTypedAndSaysSo() async throws {
        let m = try await opened()
        await m.locked()
        XCTAssertNil(m.notice)
        try await m.unlock(.password(password))
        m.hasUnsaved = true
        await m.locked()
        XCTAssertEqual(m.notice, "編集中の内容は保存していません")
        XCTAssertFalse(m.hasUnsaved)
        try await m.unlock(.password(password))
        XCTAssertNil(m.notice)
    }

    func testDeletingSelectsTheNextRow() async throws {
        let m = try await opened()
        for t in ["a", "b", "c"] { try await m.add(.login, login(t), request: UUID()) }
        m.selection = m.items[1].id
        await m.deleteAsked(m.items[1])
        XCTAssertEqual(m.selected?.title, "c")
        await m.deleteAsked(m.selected!)
        XCTAssertEqual(m.selected?.title, "a")
        rig.touch.owner = .no
        await m.deleteAsked(m.selected!)
        XCTAssertEqual(m.asking.outcome, .refused("取り消しました。何も変えていません"))
        XCTAssertEqual(m.items.count, 1)
    }

    func testAnEditCanRemoveUnreadNotes() async throws {
        let m = try await opened()
        try await m.add(.login, full("a", notes: "text"), request: UUID())
        var d = Draft(m.items[0])
        d.removesNotes = true
        try await m.edit(m.items[0], d.patch)
        XCTAssertFalse(m.items[0].hasNotes)
        XCTAssertTrue(m.items[0].hasSecret)
        d = Draft(m.items[0])
        d.removedPasskeys = [2, 0]
        XCTAssertEqual(d.patch.removedPasskeys, [0, 2])
    }

    func testANewLoginIsCalledLikeItsSiteUntilTheOwnerSaysOtherwise() {
        var d = Draft()
        d.addresses = [.init(Site(url: "https://shop.example.com/x"))]
        d.nameAfterSite(replacing: "")
        XCTAssertEqual(d.title, "shop.example.com")
        d.addresses[0].site.url = "https://other.example.com"
        d.nameAfterSite(replacing: "shop.example.com")
        XCTAssertEqual(d.title, "other.example.com")
        d.title = "mine"
        d.nameAfterSite(replacing: "other.example.com")
        XCTAssertEqual(d.title, "mine")
    }

    func testOnlyPlainWebAddressesCanBeOpened() {
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "https://user@example.com", "https://a.example\\@b.example", "https://", "example.com", "https://exa mple.com"] {
            XCTAssertNil(Site(url: bad).link, bad)
            XCTAssertEqual(Site(url: bad).parts.host, bad)
        }
        let site = Site(url: "https://a.example.com:8443/p/q?r=1#s")
        XCTAssertEqual(site.parts.host, "a.example.com:8443")
        XCTAssertEqual(site.parts.path, "/p/q?r=1#s")
        XCTAssertFalse(Site(url: "http://a.example").isEncrypted)
        XCTAssertEqual(Site(url: "http://a.example/").parts.host, "http://a.example")
    }

    func testMadePasswords() {
        for length in [12, 20, 40] {
            XCTAssertEqual(randomPassword(length: length).count, length)
            XCTAssertTrue(randomPassword(length: length, symbols: false).allSatisfy { $0.isLetter || $0.isNumber })
        }
        XCTAssertNotEqual(randomPassword(), randomPassword())
    }

    func testWhatIsSaidOfAnItem() async throws {
        let m = try await opened()
        try await m.add(.login, full("Mail", notes: "x"), request: UUID())
        XCTAssertEqual(m.items[0].spoken, "Mail、me、ログイン、ワンタイムコードあり")
        XCTAssertEqual(m.items[0].lostByDeleting, "パスワード、ワンタイムコード、メモが消えます。元に戻せません。\n\nサイトのアカウントは消えません。")
    }

    /// Through the real window, never on the screen.
    func testTheWindowSaysASecretOnlyWhileItIsShown() async throws {
        let m = try await opened()
        try await m.add(.login, full("site"), request: UUID())
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        let w = Offscreen(contentRect: .init(x: 0, y: 0, width: 960, height: 620), styleMask: .titled, backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: RootView(model: m, setup: setup).guarded().roomFor(.normal))
        w.layoutIfNeeded()
        listen()
        func texts() -> [String] { spoken(w.contentView).map(\.text) }
        func says(_ s: String) -> Bool { texts().contains { $0.contains(s) } }
        await eventually { m.phase == .open && says("site、me、ログイン、ワンタイムコードあり") }
        m.selection = m.items[0].id
        await eventually { says("パスワード、隠しています") && says("ワンタイムコード、隠しています") }
        XCTAssertFalse(says("dummy-secret"))
        await m.showAsked(.secret)
        await eventually { says("dummy-secret") }
        XCTAssertFalse(says("パスワード、隠しています"))
        m.lock()
        w.layoutIfNeeded()
        await eventually { says("ロック中") }
        XCTAssertFalse(says("dummy-secret") || says("site"))
        XCTAssertEqual(w.title, "Gluon")
        XCTAssertTrue(says("本物のパスワードは入れないでください"))
        // Whoever holds the paper can type at once.
        press("復旧コードで開く", in: w)
        await eventually { says("パスワードで開く") && w.firstResponder is NSTextView }
        w.close()
    }

    // MARK: The search field

    private struct Keys { var submitted = 0, cancelled = 0, moved = 0 }
    private final class Box { var text = "", keys = Keys() }
    private func field(_ box: Box) async -> (NSWindow, NSTextView) {
        let view = SearchField(
            text: .init(get: { box.text }, set: { box.text = $0 }), size: 13, calls: 0,
            move: { box.keys.moved += $0 }, submit: { box.keys.submitted += 1 }, cancel: { box.keys.cancelled += 1 })
        let w = Offscreen(contentRect: .init(x: 0, y: 0, width: 200, height: 40), styleMask: .titled, backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: view.guarded())
        w.layoutIfNeeded()
        await eventually { w.firstResponder is NSTextView }
        return (w, w.firstResponder as! NSTextView)
    }
    /// Makes it the event that the app is handling. It goes only to this process.
    private func handling(_ type: NSEvent.EventType = .keyDown, repeated: Bool = false) {
        let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeated, keyCode: 36)!
        NSApplication.shared.postEvent(e, atStart: true)
        _ = NSApplication.shared.nextEvent(matching: .any, until: .now, inMode: .default, dequeue: true)
    }

    func testTheReturnThatEndsAConversionCopiesNothing() async throws {
        let box = Box(), (w, editor) = await field(box), enter = #selector(NSResponder.insertNewline(_:))
        editor.setMarkedText("さーばー", selectedRange: .init(location: 4, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        for c in [enter, #selector(NSResponder.moveDown(_:)), #selector(NSResponder.cancelOperation(_:))] { editor.doCommand(by: c) }
        // Some input methods end the conversion and pass the same key on.
        handling()
        editor.insertText("サーバー", replacementRange: .init(location: NSNotFound, length: 0))
        editor.doCommand(by: enter)
        XCTAssertEqual(box.text, "サーバー")
        XCTAssertEqual([box.keys.submitted, box.keys.moved, box.keys.cancelled], [0, 0, 0])
        handling()
        editor.doCommand(by: enter)
        XCTAssertEqual(box.keys.submitted, 1)
        handling(repeated: true)
        editor.doCommand(by: enter)
        XCTAssertEqual(box.keys.submitted, 1, "a key held down")
        handling()
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual([box.keys.moved, box.keys.cancelled], [1, 1])
        w.close()
    }

    func testNothingTypedIsKeptForUndoOrChanged() async throws {
        let (w, editor) = await field(Box())
        XCTAssertFalse(editor.allowsUndo)
        XCTAssertFalse(editor.isAutomaticDashSubstitutionEnabled || editor.isAutomaticQuoteSubstitutionEnabled || editor.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(editor.isAutomaticSpellingCorrectionEnabled || editor.isContinuousSpellCheckingEnabled)
        XCTAssertEqual(w.sharingType, .none)
        w.close()
    }
}
