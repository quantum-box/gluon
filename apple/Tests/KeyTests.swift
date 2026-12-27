import AppKit
import SwiftUI
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// The real views, with keys as they arrive from the keyboard, and what VoiceOver is told.
@MainActor class ScreenCase: RigCase {
    var heard: [String] = []
    /// What the window put on the clipboard itself. The owner's own is left alone.
    var clipped: [String] = []
    private var windows: [NSWindow] = []
    private var speak: (String) -> Void = { _ in }
    private var put: (String) -> Void = { _ in }

    override func setUp() async throws {
        try await super.setUp()
        speak = Speech.say
        Speech.say = { [unowned self] in heard.append($0) }
        put = Clip.put
        Clip.put = { [unowned self] in clipped.append($0) }
    }
    override func tearDown() async throws {
        Speech.say = speak
        Clip.put = put
        for w in windows { w.contentView = nil }
        try await super.tearDown()
    }

    func show(_ v: some View, _ h: CGFloat = 620) async throws -> NSWindow {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let w = Offscreen(contentRect: .init(x: -9000, y: -9000, width: 960, height: h), styleMask: .titled, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: v.environment(\.locale, Locale(identifier: "ja_JP")))
        w.layoutIfNeeded()
        listen()
        windows.append(w)
        try await settle()
        return w
    }
    func whole(_ m: AppModel) async throws -> NSWindow {
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        return try await show(RootView(model: m, setup: setup).guarded().roomFor(.normal))
    }
    func settle() async throws { try await Task.sleep(for: .milliseconds(500)) }
    func key(_ c: String, _ code: UInt16, _ w: NSWindow, repeated: Bool = false) async throws {
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: repeated, keyCode: code)!
        NSApplication.shared.postEvent(e, atStart: true)
        _ = NSApplication.shared.nextEvent(matching: .keyDown, until: .now, inMode: .default, dequeue: true)
        w.sendEvent(e)
        try await settle()
    }
    func enter(_ w: NSWindow, repeated: Bool = false) async throws { try await key("\r", 36, w, repeated: repeated) }
    func type(_ s: String, _ w: NSWindow, line: UInt = #line) async throws {
        await eventually(line: line) { w.firstResponder is NSTextView }
        let editor = try XCTUnwrap(w.firstResponder as? NSTextView, "no field has the keyboard", line: line)
        editor.insertText(s, replacementRange: .init(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(200))
    }
    /// What can be seen without scrolling. `least` is the height that is covered at the bottom.
    func inView(_ text: String, _ w: NSWindow, above least: CGFloat = 0) -> Bool {
        let s = NSSelectorFromString("accessibilityFrame")
        typealias F = @convention(c) (NSObject, Selector) -> NSRect
        var all = w.convertToScreen(w.contentView!.convert(w.contentView!.bounds, to: nil))
        (all.origin.y, all.size.height) = (all.minY + least, all.height - least)
        return spoken(w.contentView).contains { $0.text.contains(text) && $0.element.responds(to: s) && all.contains(unsafeBitCast($0.element.method(for: s), to: F.self)($0.element, s)) }
    }
    func scroll(_ w: NSWindow, toEnd: Bool) async throws {
        func all(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(all) }
        let page = try XCTUnwrap(w.contentView.map(all)?.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }), document = try XCTUnwrap(page.documentView)
        page.contentView.scroll(to: .init(x: 0, y: toEnd == document.isFlipped ? max(0, document.frame.height - page.contentView.bounds.height) : 0))
        page.reflectScrolledClipView(page.contentView)
        try await settle()
    }
    func isOn(_ name: String, _ w: NSWindow, line: UInt = #line) throws -> Bool {
        let e = try XCTUnwrap(spoken(w.contentView).first { $0.text == name }, "no \(name)", line: line).element
        let s = NSSelectorFromString("isAccessibilityEnabled")
        typealias F = @convention(c) (NSObject, Selector) -> Bool
        return unsafeBitCast(e.method(for: s), to: F.self)(e, s)
    }
}

@MainActor final class KeyTests: ScreenCase {
    // MARK: The filled button

    func testTheFilledButtonIsOffWhileItCanDoNothing() async throws {
        let m = try await opened()
        m.begin(.recovery)
        var w = try await whole(m)
        XCTAssertFalse(try isOn("次へ", w), "an empty field")
        try await type(password, w)
        XCTAssertTrue(try isOn("次へ", w))
        m.job?.stop()

        await m.locked()
        m.begin(.startOver)
        w = try await whole(m)
        XCTAssertFalse(try isOn("新しいパスワードを決める", w), "not understood")
        m.job?.understood = true
        try await settle()
        XCTAssertTrue(try isOn("新しいパスワードを決める", w))
    }

    func testAReplacementThatIsBlockedCannotBegin() async throws {
        let painted = Painted(newRig().transport()), m = AppModel(painted)
        await m.start()
        try await m.create(password: password)
        m.begin(.rotation)
        let good = try await whole(m)
        XCTAssertTrue(try isOn("始める", good))
        m.job?.stop()
        painted.extra.withLock { $0 = true }
        await m.start()
        m.begin(.rotation)
        XCTAssertNotNil(m.job?.blocked)
        let w = try await whole(m)
        XCTAssertFalse(try isOn("始める", w))
    }

    // MARK: Return

    func testReturnGoesOnFromTheRecoveryCodeShownOrHidden() async throws {
        for hidden in [false, true] {
            var (text, submitted) = ("", 0)
            let w = try await show(CodeField(text: Binding { text } set: { text = $0 }, first: true) { submitted += 1 }, 200)
            if hidden {
                press("入力を隠す", in: w)
                try await settle()
            }
            try await type("VLT1-AAAAA", w)
            try await enter(w, repeated: true)
            XCTAssertEqual(submitted, 0, "held down, hidden \(hidden)")
            try await enter(w)
            XCTAssertEqual([submitted, text.count], [1, 10], "hidden \(hidden)")
        }
    }

    func testAHeldReturnDoesNotPassThePaper() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job), w = try await whole(m)
        try await type(password, w)
        try await enter(w)
        await eventually { j.page == .code }
        try await settle()
        try await enter(w, repeated: true)
        XCTAssertEqual(j.page, .code)
        try await enter(w)
        XCTAssertEqual(j.page, .typeCode)
        try await type(j.code, w)
        try await enter(w)
        await eventually { j.page == .done }

        await m.locked()
        XCTAssertEqual(j.code, "", "a lock leaves nothing in the job")
    }

    func testReturnOpensWithARecoveryCode() async throws {
        let m = try await opened(), code = try await m.prepareRecovery(.password(password))
        try await m.confirmRecovery(typed: code)
        await m.locked()
        let w = try await whole(m)
        press("復旧コードで開く", in: w)
        try await settle()
        try await type(code, w)
        try await enter(w)
        await eventually { m.phase == .open }
    }

    // MARK: Where the keyboard is

    func testTheKeyboardStaysAfterAWrongWordAndBothAreTold() async throws {
        let m = AppModel(newRig().transport())
        await m.start()
        let j = try XCTUnwrap(m.job), w = try await whole(m)
        await j.next()
        await j.next()
        try await settle()
        heard = []
        try await type("wrong", w)
        try await enter(w)
        XCTAssertTrue(heard.contains { $0.contains("1語目") }, "\(heard)")
        heard = []
        try await type("er", w)
        XCTAssertTrue(j.typed.hasSuffix("er"), "the keyboard is still there")
        j.typed = j.words[0] + "-x"
        await j.next()
        try await settle()
        XCTAssertTrue(heard.contains { $0.contains("2語目") }, "\(heard)")
        heard = []
        await j.next()
        try await settle()
        XCTAssertEqual(heard.filter { $0.contains("2語目") }.count, 1, "the same slip again")
    }

    func testChangingAPasswordMovesTheKeyboardToIt() async throws {
        let m = try await opened()
        try await m.add(.login, login("one"), request: UUID())
        let w = try await show(EditorSheet(model: m, item: m.items[0]), 560)
        press("パスワードを変える", in: w)
        try await settle()
        let field = try XCTUnwrap((w.firstResponder as? NSTextView)?.delegate as? NSView)
        XCTAssertTrue(field is NSSecureTextField, "\(field)")
        heard = []
        rig.touch.owner = .silent
        try await type("abc", w)
        press("保存", in: w)
        try await settle()
        XCTAssertTrue(heard.contains { $0.contains("確認を待っています") }, "\(heard)")
    }

    // MARK: What is told

    func testAFailedSaveIsTold() async throws {
        let m = try await opened()
        rig.engine.failing.withLock { $0[.add] = .storage }
        let w = try await show(EditorSheet(model: m, name: "two"), 560)
        press("保存", in: w)
        try await settle()
        XCTAssertTrue(heard.contains { $0.contains("ディスク") }, "\(heard)")
    }

    func testMovingFromTheSearchFieldIsToldAndSoIsALostAgent() async throws {
        let m = try await opened()
        for t in ["one", "two", "three"] { try await m.add(.login, login(t), request: UUID()) }
        let w = try await whole(m)
        try await type("t", w)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(heard.contains { $0.hasPrefix("2件。") }, "\(heard)")
        heard = []
        try await key("\u{F701}", 125, w)
        XCTAssertEqual(heard, [try XCTUnwrap(m.selected).spoken])
        heard = []
        rig.dropConnections()
        await eventually { m.phase != .open }
        try await settle()
        XCTAssertTrue(heard.contains { $0.contains("接続が切れました") }, "\(heard)")
    }

    func testARefusedTouchIDIsTold() async throws {
        let m = try await opened()
        await m.locked()
        await m.refreshTouchID()
        let w = try await whole(m)
        rig.touch.owner = .no
        try await enter(w)
        try await settle()
        XCTAssertTrue(heard.contains { $0.contains("取り消しました") }, "\(heard)")
    }

    // MARK: Sizes

    func testTheChoiceBesideEachOtherFollowsTheTextSize() async throws {
        var chosen = Kind.login
        func control(_ size: TextSize) async throws -> NSSegmentedControl {
            let v = Segments(name: "種類", all: Kind.allCases.map { ($0, $0.name) }, value: Binding { chosen } set: { chosen = $0 }).environment(\.zoom, size.zoom)
            let w = try await show(v, 200)
            func find(_ v: NSView) -> NSSegmentedControl? { v as? NSSegmentedControl ?? v.subviews.lazy.compactMap(find).first }
            return try XCTUnwrap(w.contentView.flatMap(find))
        }
        let (small, large) = (try await control(.normal), try await control(.largest))
        XCTAssertGreaterThan(large.frame.width, small.frame.width * 1.2)
        XCTAssertLessThan(large.frame.width, 410, "wider than its place in the sheet")
        large.selectedSegment = 1
        large.sendAction(large.action, to: large.target)
        XCTAssertEqual(chosen, Kind.allCases[1])
    }

    func testSettingsFitOnASmallScreen() {
        XCTAssertEqual(SettingsPage<EmptyView>.height(840, on: 1200), 840)
        XCTAssertEqual(SettingsPage<EmptyView>.height(840, on: 800), 690)
    }
}
