import SwiftUI
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// The way of a new owner, on the screens themselves.
@MainActor final class StartTests: ScreenCase {
    private func says(_ text: String, _ w: NSWindow) -> Bool { spoken(w.contentView).contains { $0.text.contains(text) } }
    /// So that nothing of a test is kept for the next one.
    private let store = UserDefaults(suiteName: "gluon-start-tests")!

    override func setUp() async throws {
        try await super.setUp()
        store.removePersistentDomain(forName: "gluon-start-tests")
    }
    override func tearDown() async throws {
        store.removePersistentDomain(forName: "gluon-start-tests")
        try await super.tearDown()
    }
    private func window(_ m: AppModel, _ led: @escaping (SettingsTab) -> Void = { _ in }) async throws -> NSWindow {
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        return try await show(RootView(model: m, setup: setup, openSettings: led).guarded().roomFor(.normal).defaultAppStorage(store))
    }

    func testANewOwnerTypesOnePasswordAndHasAnOpenVault() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        let w = try await window(m)
        XCTAssertTrue(says("マスターパスワードを決める", w))
        try await type(other, w)
        await eventually { m.job?.ready == true }
        try await settle()
        press("保管庫を作る", in: w)
        await eventually { m.job?.page == .save && says("復旧コードを保存…", w) }
        XCTAssertEqual(m.phase, .open)
        XCTAssertFalse(says(other, w))
        press("あとで", in: w)
        await eventually { m.job == nil && says("はじめにしておくこと", w) }
        XCTAssertTrue(says("パスワードを忘れると、全部の項目を失います", w))
    }

    /// Paper that means nothing yet is not left behind without a word.
    func testPuttingOffACodeThatWasShownIsAskedAbout() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        let w = try await window(m), j = try XCTUnwrap(m.job)
        j.password = other
        await eventually { j.ready }
        await j.next()
        await j.show()
        try await settle()
        press("あとで", in: w)
        try await settle()
        XCTAssertTrue(m.job === j, "the question stands before it")
        j.later()
        XCTAssertNil(m.job)
        XCTAssertEqual([m.phase == .open, m.lacksCode], [true, true])
    }

    func testTheListIsInNoOrderAndCanBeHidden() async throws {
        let m = try await opened()
        var led: [SettingsTab] = []
        let w = try await window(m) { led.append($0) }
        press("Chromeで使う、まだ", in: w)
        try await settle()
        XCTAssertTrue(says("Chromeで使う、済み", w))
        press("Safariで使う、手順は、設定の「ブラウザ」にあります", in: w)
        XCTAssertEqual(led, [.browsers])
        try await m.add(.login, login("one"), request: UUID())
        try await settle()
        await eventually { says("残り3", w) }
        XCTAssertFalse(says("この一覧を隠す", w), "never in the way of an item")
        press("はじめにしておくこと、残り3", in: w)
        await eventually { says("この一覧を隠す", w) }
        press("この一覧を隠す", in: w)
        try await settle()
        XCTAssertFalse(says("はじめにしておくこと", w))
        XCTAssertTrue(says("復旧コードがありません", w), "hiding the list does not hide what could be lost")
        XCTAssertEqual(store.string(forKey: FirstSteps.key), "hidden chrome")
        press("作る…", in: w)
        await eventually { m.job?.kind == .recovery }
    }

    func testWhatIsKeptAboutTheListIsReadAgain() {
        var list = FirstSteps()
        XCTAssertEqual(FirstSteps(rawValue: list.rawValue), list)
        (list.isHidden, list.ticked) = (true, [.move, .safari])
        XCTAssertEqual(FirstSteps(rawValue: list.rawValue), list)
        XCTAssertEqual(FirstSteps(rawValue: "of a later version"), FirstSteps())
    }

    func testAnImportStartsWithNothingChosenAndIsRepeatedAsItWas() async throws {
        let m = try await opened(), file = root.appending(path: "x.1pux")
        try export(3, to: file)
        m.begin(.importing)
        let j = try XCTUnwrap(m.job)
        await j.readExport(file)
        let w = try await window(m)
        XCTAssertTrue(says("全部は入れないでください", w))
        XCTAssertEqual([j.chosen.isEmpty, j.ready], [true, false])
        // Nothing was done, so the owner may choose again.
        j.pick([0, 2])
        for refusal in [Failure.resourceLimit, .promptOpen, .tooManyCancels] {
            rig.engine.failing.withLock { $0[.commitImport] = refusal }
            await j.next()
            XCTAssertFalse(j.hasTried)
        }
        rig.engine.failing.withLock { $0 = [:] }
        try await settle()
        XCTAssertTrue(says("何も取り込みません", w))
        j.pick([1])
        XCTAssertEqual(j.chosen, [1])
        // Nobody knows whether this one was.
        rig.engine.failing.withLock { $0[.commitImport] = .checkpointUnavailable }
        await j.next()
        rig.engine.failing.withLock { $0 = [:] }
        XCTAssertTrue(j.hasTried)
        try await settle()
        XCTAssertFalse(says("何も取り込みません", w))
        XCTAssertTrue(says("もう入っているかもしれません", w))
        j.pick([0, 1, 2])
        XCTAssertEqual(j.chosen, [1])
        await j.next()
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(m.items.map(\.title), ["Example 1"])
    }

    func testACsvFileSaysWhatIsThereAlreadyAndWhichRowsAreMissing() async throws {
        let m = try await opened(), file = root.appending(path: "dummy.csv")
        let head = "name,url,username,password,note\n"
        try Data((head + "Example,https://example.com/,me,dummy-1,\n").utf8).write(to: file)
        m.begin(.importing)
        var j = try XCTUnwrap(m.job)
        await j.readExport(file)
        XCTAssertEqual(j.preview?.items.map(\.twin), [.alone])
        XCTAssertEqual(j.preview?.rows, [])
        j.pick([0])
        await j.next()
        XCTAssertEqual(j.page, .done)
        j.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the owner deletes it")

        let again = "Again,https://example.com/login,me,dummy-2,\nbroken\nNew,https://new.example/,me,dummy-3,\nTwice,https://new.example/,me,dummy-4,\n"
        try Data((head + again).utf8).write(to: file)
        m.begin(.importing)
        j = try XCTUnwrap(m.job)
        await j.readExport(file)
        XCTAssertEqual(j.preview?.items.map(\.twin), [.here, .alone, .earlier])
        XCTAssertEqual(j.preview?.rows, [3])
        XCTAssertTrue(j.chosen.isEmpty)
        let w = try await window(m)
        XCTAssertTrue(says("もうGluonにあります", w))
        XCTAssertTrue(says("ファイルの中の行: 3", w))
        j.pick([0])
        await j.next()
        XCTAssertEqual(m.items.map(\.title).sorted(), ["Again", "Example"], "the one that was there stays")
    }

    func testAnImportThatWasDoneWithoutAnAnswerIsNotDoneTwice() async throws {
        let m = try await opened(), file = root.appending(path: "x.1pux")
        try export(1, to: file)
        m.begin(.importing)
        let j = try XCTUnwrap(m.job)
        await j.readExport(file)
        j.pick([0])
        rig.engine.lying.withLock { $0[.commitImport] = .indeterminate }
        await j.next()
        rig.engine.lying.withLock { $0 = [:] }
        XCTAssertTrue(j.hasTried)
        await j.next()
        await m.locked()
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("取り込みが終わったか確認できません"))
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items.count, 1)
    }

    /// It may only end a word, or look for the next item.
    func testReturnInTheSearchImportsNothing() async throws {
        let m = try await opened(), file = root.appending(path: "x.1pux")
        try export(3, to: file)
        m.begin(.importing)
        let j = try XCTUnwrap(m.job)
        await j.readExport(file)
        j.pick([0])
        let w = try await window(m)
        func fields(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + v.subviews.flatMap(fields) }
        w.makeFirstResponder(try XCTUnwrap(fields(try XCTUnwrap(w.contentView)).first))
        let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
        editor.setMarkedText("れい", selectedRange: .init(location: 2, length: 0), replacementRange: .init(location: NSNotFound, length: 0))
        try await enter(w)
        editor.unmarkText()
        try await enter(w)
        XCTAssertEqual([rig.engine.count(.commitImport), rig.touch.texts.count], [0, 0])
        XCTAssertEqual(j.page, .found)
    }

    func testTheOwnerIsToldWhoeverHasTheCodeAndToMoveTheFile() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        let w = try await window(m), j = try XCTUnwrap(m.job)
        j.password = other
        await eventually { j.ready }
        await j.next()
        try await settle()
        XCTAssertTrue(says("このコードと保管庫の両方を持つ人は、全部を開けます", w))
        XCTAssertTrue(says("このMacからは消してください", w))
        await j.save(to: root.appending(path: "code.pdf"), draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) })
        try await settle()
        XCTAssertTrue(says("このMacのファイルは消してください", w))
        press("済みました", in: w)
        await eventually { m.savedCode == nil }
    }

    func testStoppingWithASavedCodeIsAskedAbout() async throws {
        let m = try await opened()
        m.begin(.rotation)
        let w = try await window(m), j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        j.password = other
        await eventually { j.ready }
        await j.next()
        await j.save(to: root.appending(path: "code.pdf"), draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) })
        try await settle()
        press("やめる", in: w)
        try await settle()
        XCTAssertTrue(m.job === j, "the question stands before it")
        XCTAssertTrue(j.ifStopped.contains("USBメモリなどに移したものも"))
        XCTAssertFalse(j.ifStopped.contains("紙"), "there is none")
    }

    func testAPrintedCodeThatIsPutOffIsNotCalledRegistered() async throws {
        let m = try await opened(), backup = root.appending(path: "a.gluonbackup")
        _ = try await m.backup(to: backup, .password(password))
        await m.locked()
        m.begin(.restore)
        let j = try XCTUnwrap(m.job)
        j.choose(backup)
        j.entry.text = password
        await j.next()
        await j.next()
        j.password = other
        await eventually { j.ready }
        await j.next()
        await j.print { _ in true }
        j.later()
        XCTAssertEqual([j.page == .done, m.lacksCode], [true, true])
        let w = try await window(m)
        XCTAssertFalse(says("新しいものを登録しました", w))
        XCTAssertTrue(says("新しい保管庫には、まだありません", w))
        XCTAssertTrue(says("手順4、復旧コードを保存、今ここ", w))
    }

    func testWhoeverOpenedWithTheCodeReplacesTheKeysWithIt() async throws {
        let m = try await opened(), code = try await m.prepareRecovery(.password(password))
        try await m.confirmRecovery(kept: code)
        await m.locked()
        try await m.unlock(.recoveryCode(code))
        m.begin(.rotation)
        let j = try XCTUnwrap(m.job), w = try await window(m)
        XCTAssertTrue(j.entry.usesCode)
        XCTAssertTrue(says("今の復旧コード", w))
        XCTAssertFalse(says("今のパスワード", w))
        j.entry.text = code
        await j.next()
        XCTAssertEqual(j.page, .password)
    }

    /// A field that hides letters takes only what a plain keyboard has.
    func testLettersThatCannotBeTypedHiddenAreTold() async throws {
        for s in ["さくら", "ａｂｃ", "Пароль", "비밀", "a　b"] { XCTAssertTrue(s.needsEye, s) }
        for s in ["Käse Straße Türklinke Vögel", "e\u{301}", "Việt", "a €-b", "plain"] { XCTAssertFalse(s.needsEye, s) }
        let m = AppModel(newRig().transport())
        await m.start()
        let w = try await window(m), j = try XCTUnwrap(m.job)
        j.password = "Käse Straße Türklinke Vögel"
        await eventually { j.ready }
        try await settle()
        XCTAssertFalse(says("全角", w))
        XCTAssertTrue(says("ä や é のような文字", w))
        j.password = "さくらの下でねこが七回おどった"
        await eventually { j.ready }
        try await settle()
        XCTAssertTrue(says("目のボタンを押して文字を出さないと打てません", w))
        await j.next()
        j.later()
        await m.locked()
        try await settle()
        try await type("sakura", w)
        try await enter(w)
        await eventually { says(String.eyeHint, w) }
    }
}
