import AppKit
import Synchronization
import SwiftUI
import XCTest
@testable import GluonAgentCore
@testable import GluonCore
import GluonPhoneLink

/// Never on the screen, but says that it is in front, so that everything is drawn as in use.
final class Offscreen: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var backingScaleFactor: CGFloat { 2 }
    override func makeKeyAndOrderFront(_ sender: Any?) {}
    override func orderFront(_ sender: Any?) {}
    override func orderFrontRegardless() {}
}

/// Changes what the vault says, for what a test cannot make it hold.
final class Painted: VaultTransport {
    let inner: any VaultTransport
    let status = Mutex<UInt64?>(nil), origin = Mutex<Value?>(nil), extra = Mutex(false)
    let backups = Mutex<Backups?>(nil)
    init(_ inner: any VaultTransport) { self.inner = inner }
    func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
        if op == AgentOp.backups.rawValue, let b = backups.withLock({ $0 }) { return VaultReply(value: .list(b.value)) }
        let reply = try inner.send(op, request, file)
        guard case .list(var all) = reply.value else { return reply }
        if op == Op.state.rawValue {
            if let s = status.withLock({ $0 }) { all[0] = .number(s) }
            if let o = origin.withLock({ $0 }) { all[3] = o }
        }
        if op == Op.list.rawValue, extra.withLock({ $0 }) {
            for (i, v) in all.enumerated() {
                guard case .list(var one) = v, case .text(let title) = one[3] else { continue }
                if title == "Example Mail" { one[10] = .list([.list([.text("example.com"), .text("hanako")])]) }
                if title == "新しいノートPC" { one[10] = .list([.list([.text("login.example.org"), .text("hanako")])]) }
                all[i] = .list(one)
            }
            all.append(.list([.bytes(Data(repeating: 9, count: 16)), .bytes(Data()), .number(0), .text(""), .text(""), .list([]), .number(0), .number(0), .number(0), .list([]), .list([]), .list([]), .list([])]))
        }
        return VaultReply(value: .list(all))
    }
    func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) { inner.onNews(act) }
}

/// What a screen reader is given. SwiftUI's elements answer the messages, but do not declare the protocol.
@MainActor func spoken(_ e: Any?) -> [(text: String, element: NSObject)] {
    guard let e = e as? NSObject else { return [] }
    func ask(_ name: String) -> Any? { e.responds(to: NSSelectorFromString(name)) ? e.perform(NSSelectorFromString(name))?.takeUnretainedValue() : nil }
    let own = ["accessibilityLabel", "accessibilityValue", "accessibilityTitle", "accessibilityHelp"].compactMap { ask($0) as? String }.filter { !$0.isEmpty }
    return own.map { ($0, e) } + (ask("accessibilityChildren") as? [Any] ?? []).flatMap { spoken($0) }
}
@MainActor func listen() {
    // As a screen reader does; without it SwiftUI makes no elements.
    NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
}
/// A Japanese text of ours as it is in the language that the tests run in, for the pictures in English.
func here(_ text: String) -> [String] {
    guard Texts.now.language != "ja" else { return [text] }
    return Texts("ja").keys(of: text) + [text] // or it is in that language already
}
@MainActor func press(_ name: String, in w: NSWindow, line: UInt = #line) {
    let all = spoken(w.contentView), names = here(name)
    let button = NSSelectorFromString("accessibilityRole")
    guard let e = all.first(where: { names.contains($0.text) && $0.element.responds(to: button) && $0.element.perform(button)?.takeUnretainedValue() as? String == "AXButton" })?.element else {
        return XCTFail("no \(name) in \(all.map { ($0.text, type(of: $0.element)) })", line: line)
    }
    _ = e.perform(#selector(NSAccessibilityElement.accessibilityPerformPress)) // answers with a plain yes or no, not an object
}

struct AlwaysThere: Registration { // stands in for macOS
    var status: Registered { .yes }
    func register() throws {}
    func unregister() async throws {}
    func openSettings() {}
}

/// Draws the app's own views into files, only if asked:
/// `TEST_RUNNER_GLUON_PICTURES=<folder> apple/build.sh test -only-testing:GluonTests/Pictures`
/// In English with `-testLanguage en -testRegion US` after it.
@MainActor final class Pictures: RigCase {
    private var folder: URL?
    private var only: String { ProcessInfo.processInfo.environment["GLUON_ONLY"] ?? "" }

    override func setUp() async throws {
        try await super.setUp()
        guard let path = ProcessInfo.processInfo.environment["GLUON_PICTURES"], !path.isEmpty else { throw XCTSkip("draws only when asked") }
        let folder = URL(filePath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.folder = folder
        executionTimeAllowance = 300 // dozens of pictures, on a Mac that may be busy
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private enum Look: String { case light, dark }

    private func shot(
        _ name: String, _ w: CGFloat = 960, _ h: CGFloat = 620, _ look: Look = .light, size: TextSize = .normal, tools: Bool = true,
        of view: some View, then: (NSWindow) async throws -> Void = { _ in }
    ) async throws {
        let view = view.defaultAppStorage(store)
        guard let folder, only.isEmpty || only.split(separator: ",").contains(where: { name.hasPrefix($0) }) else { return }
        let sized = tools ? AnyView(view.roomFor(size)) : AnyView(view.environment(\.zoom, size.zoom))
        let root = sized.environment(\.locale, Texts.now.locale).environment(\.controlActiveState, .key).tint(.fill)
        let window = Offscreen(contentRect: .init(x: 0, y: 0, width: w, height: h), styleMask: tools ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: look == .dark ? .darkAqua : .aqua)
        window.title = "Gluon"
        let host = NSHostingView(rootView: AnyView(root))
        if tools { host.sceneBridgingOptions = [.toolbars, .title] }
        window.contentView = host
        window.setFrame(.init(x: 0, y: 0, width: w, height: h), display: false)
        window.layoutIfNeeded()
        listen()
        try await Task.sleep(for: .milliseconds(500))
        try await then(window)
        try await Task.sleep(for: .milliseconds(400))
        window.layoutIfNeeded()
        XCTAssertFalse(window.isVisible)
        if tools { XCTAssertEqual(window.frame.size, .init(width: w, height: h), "\(name) does not fit") }
        let all = tools ? window.contentView!.superview! : host
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(all.bounds.width * 2), pixelsHigh: Int(all.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = all.bounds.size
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: rep.size).fill()
            NSGraphicsContext.restoreGraphicsState()
            all.cacheDisplay(in: all.bounds, to: rep)
        }
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appending(path: "\(name)-\(look.rawValue).png"))
        window.contentView = nil
        window.close()
    }

    private func patch(kind: Kind = .login, _ title: String, _ user: String = "", code: Bool = false, notes: String = "", site: String = "", field: String = "", secret: String = "dummy-Secret-0O1lI") -> (Kind, Patch) {
        var d = Draft()
        (d.kind, d.title, d.username, d.secret, d.notes) = (kind, title, user, kind == .note ? "" : secret, notes)
        if code { d.oneTimeCode = "JBSWY3DPEHPK3PXP" }
        if !site.isEmpty { d.addresses = [.init(Site(url: site))] }
        if !field.isEmpty { d.fields = [.init(name: field, hidden: false)]; d.fields[0].value = "staging" }
        return (kind, d.patch)
    }
    /// Into the field that has the keyboard.
    private func type(_ text: String, in w: NSWindow, enter: Bool = false) {
        guard let editor = w.firstResponder as? NSTextView else { return XCTFail("the keyboard is with \(String(describing: w.firstResponder))") }
        editor.insertText(text, replacementRange: .init(location: NSNotFound, length: 0))
        if enter { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) }
    }
    private static let long = "東京中央オンライン書店の会員ページと定期購読の管理用アカウント"

    private func vault(long: Bool = false, own: OwnPasskeys? = nil) async throws -> (AppModel, Painted) {
        let painted = Painted(newRig(promptLimit: .seconds(60), own: own).transport())
        let m = AppModel(painted)
        m.readingTime = .zero
        await m.start()
        try await m.create(password: password)
        await m.locked() // Touch ID is there from the second opening on
        try await m.unlock(.password(password))
        var all = [
            patch("Example Mail", "hanako@example.com", code: true, notes: "ダミーのメモ", site: "https://mail.example.com"),
            patch("青空銀行（ダミー）", "hanako", code: true), patch("図書館カード", "0000-1234"),
            patch(kind: .token, "Sample Deploy Token", site: "https://api.example.com", field: "環境"),
            patch(kind: .sshKey, "自宅サーバー", "dummy-user", field: "接続先"),
            patch(kind: .note, "旅行の予約番号", notes: "ホテル（ダミー）: 0000-1111\n飛行機（ダミー）: DUMMY9\n\n14時から入れる。朝食つき。"),
            patch("新しいノートPC", secret: ""),
        ]
        if long { all.append(patch(Self.long, "very.long.dummy.address.for.testing@mail.subdomain.example.com", code: true, notes: "x", site: "https://accounts.members.subscriptions.bookstore.example.com/ja-JP/account/settings/security/two-factor?return=/orders/2026/12")) }
        for (kind, p) in all { try await m.add(kind, p, request: UUID()) }
        painted.extra.withLock { $0 = true }
        await m.start()
        return (m, painted)
    }
    /// The owner's own settings are left alone.
    private let store = UserDefaults(suiteName: "gluon-pictures")!
    private func window(_ m: AppModel) async -> some View {
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        return RootView(model: m, setup: setup)
    }
    private func all<V: NSView>(_ type: V.Type, in v: NSView) -> [V] { (v as? V).map { [$0] } ?? [] + v.subviews.flatMap { all(type, in: $0) } }
    private func select(_ m: AppModel, _ title: String) { m.selection = m.items.first { $0.name == title }?.id }

    func testLocked() async throws {
        let (m, _) = try await vault()
        await m.locked()
        let v = await window(m)
        try await shot("01-locked", of: v)
        try await shot("01-locked", 960, 620, .dark, of: v)
        try await shot("92-large-text-locked-minimum", 900, 660, size: .largest, of: v)
        try await shot("02-locked-wrong-minimum", 760, 480, of: v) { w in
            type("wrong", in: w, enter: true)
            await eventually { m.working }
            await eventually { !m.working }
            try await Task.sleep(for: .milliseconds(500))
        }
        XCTAssertEqual(m.phase, .locked)
        try await shot("03-locked-recovery-code", of: v) { w in
            press("復旧コードで開く", in: w)
            try await Task.sleep(for: .milliseconds(300))
            type("DUMMY-CODE-AAAA-BBBB", in: w)
        }
        m.notice = AppModel.outcome(.rotate, .success(true))
        try await shot("03-locked-after-replacement", 760, 480, of: v)
        try await shot("03-locked-after-replacement-largest", 900, 660, size: .largest, of: v)
    }

    func testAPasskeyForGluonItself() async throws {
        let (m, _) = try await vault(own: OwnPasskeys("gluon.example.com", FakeBox()))
        m.passkeys = FakePasskeys()
        for (name, added) in [("none", false), ("added", true)] {
            if added { try await m.addOwnPasskey(password: password) }
            for look in [Look.light, .dark] {
                let v = SettingsPage(height: 600) { LockSettings(model: m) }.tint(nil as Color?).background(Color(nsColor: .windowBackgroundColor))
                try await shot("71-settings-lock-passkey-\(name)", 560, 600, look, tools: false, of: v)
            }
        }
        try await shot("71-passkey-add", 460, 360, tools: false, of: AddPasskeySheet(model: m).background(Color(nsColor: .windowBackgroundColor)))
        rig.touch.fingers = Data([2]) // others than before, so Touch ID has to wait
        await m.locked()
        try await shot("01-locked-passkey", of: await window(m))
        try await shot("01-locked-passkey-largest", 900, 660, size: .largest, of: await window(m))
    }

    func testItems() async throws {
        let (m, painted) = try await vault()
        let v = await window(m)
        func item(_ name: String, _ title: String, _ w: CGFloat = 960, _ h: CGFloat = 620, _ look: Look = .light, size: TextSize = .normal, _ more: () async throws -> Void = {}) async throws {
            try await shot(name, w, h, look, size: size, of: v) { _ in
                select(m, title)
                try await more()
            }
        }
        for look in [Look.light, .dark] {
            try await item("04-login", "Example Mail", 960, 620, look)
            try await item("05-login-copied", "Example Mail", 960, 620, look) { await m.copyAsked(.secret) }
            try await item("05-login-copied-then-back", "Example Mail", 960, 620, look) {
                await m.copyAsked(.secret)
                m.left()
                m.cameBack()
            }
            try await item("06-code-shown", "Example Mail", 960, 620, look) { await m.showCodeAsked() }
        }
        try await item("06-everything-shown", "Example Mail") { await m.showAsked(.secret); await m.showAsked(.notes) }
        try await item("07-login-waiting", "Example Mail") {
            rig.touch.owner = .silent
            Task { await m.copyAsked(.secret) }
        }
        m.asking.stop()
        await eventually { !m.asking.waiting }
        rig.touch.owner = .no
        try await item("08-login-cancelled", "Example Mail") { select(m, "図書館カード"); select(m, "Example Mail"); await m.copyAsked(.secret) }
        rig.touch.owner = .yes
        try await item("11-note-hidden", "旅行の予約番号")
        try await item("12-note-shown", "旅行の予約番号") { await m.showAsked(.notes) }
        try await item("13-token", "Sample Deploy Token")
        try await item("14-ssh-key", "自宅サーバー")
        try await item("15-passkey-only", "新しいノートPC")
        try await item("16-damaged-minimum", "読めない項目", 760, 480)
        try await item("90-large-text", "Example Mail", 960, 620, size: .large)
        try await item("91-large-text-minimum", "Example Mail", 900, 660, size: .largest) { await m.showCodeAsked() }
        try await shot("18-searching", of: v) { _ in m.search = "さーばー" }
        try await shot("19-no-result", of: v) { _ in m.search = "としょかん館" }
        try await shot("19-nothing-selected", of: v)
        painted.origin.withLock { $0 = nil }
    }

    func testShelves() async throws {
        let (m, _) = try await vault()
        func item(_ title: String) throws -> Item { try XCTUnwrap(m.items.first { $0.name == title }) }
        var p = Patch()
        p.secret = "password1"
        try await m.edit(try item("Example Mail"), p)
        for (title, tags) in [("Example Mail", ["仕事", "メール"]), ("図書館カード", ["家"])] { await m.arrangeAsked(try item(title)) { ($0.favorite, $0.tags) = (true, tags) } }
        await m.archiveAsked(try item("旅行の予約番号"))
        await m.refreshReviews()
        let v = await window(m)
        for look in [Look.light, .dark] { try await shot("81-tags-and-advice", 960, 760, look, of: v) { _ in select(m, "Example Mail") } }
        try await shot("81-tags-and-advice-largest", 900, 660, size: .largest, of: v) { _ in select(m, "Example Mail") }
        try await shot("82-favorites", of: v) { _ in m.filter = .favorites }
        try await shot("83-archive", of: v) { _ in
            m.filter = .archive
            select(m, "旅行の予約番号")
        }
        try await shot("84-nothing-with-that", 760, 480, of: v) { _ in m.filter = .kind(.note) }
        let mail = try item("Example Mail")
        await m.trashAsked(try item("図書館カード"))
        try await shot("86-trash", of: v) { _ in
            m.filter = .trash
            select(m, "図書館カード")
        }
        await m.keepMade("kT9_vLq2-xWzRmA4pNcd", site: "example.com")
        for look in [Look.light, .dark] {
            try await shot("87-made", 580, 300, look, tools: false, of: MadeSheet(model: m).tint(nil as Color?).background(Color(nsColor: .windowBackgroundColor)))
            try await shot("88-large-type", 640, 320, look, tools: false, of: VStack(alignment: .leading, spacing: 14) { Large(text: "kT9_vLq2-xWzRmA4pNcd") }.padding(24).background(Color(nsColor: .windowBackgroundColor)))
        }
        let plain = Color(nsColor: .windowBackgroundColor)
        try await shot("89-new-vault", 420, 300, tools: false, of: SpaceNameSheet(model: m, space: nil).tint(nil as Color?).background(plain))
        let id = try await m.name(nil, "仕事"), work = try XCTUnwrap(m.spaces.first { $0.id == id })
        await m.arrangeAsked(mail) { $0.space = id }
        try await shot("90-move", 420, 320, tools: false, of: SpaceSheet(model: m, item: try item("Example Mail")).tint(nil as Color?).background(plain))
        try await shot("91-delete-vault", 420, 260, tools: false, of: DropSpaceSheet(model: m, space: work).tint(nil as Color?).background(plain))
        try await shot("92-in-a-vault", of: v) { _ in
            m.filter = .space(work)
            select(m, "Example Mail")
        }
        try await shot("85-tags", 420, 380, tools: false, of: TagSheet(model: m, item: mail).tint(nil as Color?).background(Color(nsColor: .windowBackgroundColor)))
    }

    func testLongAndBanner() async throws {
        let (m, painted) = try await vault(long: true)
        painted.status.withLock { $0 = Status.interrupted.rawValue }
        painted.origin.withLock { $0 = .list([.number(0)]) }
        await m.start()
        let v = await window(m)
        try await shot("09-long-minimum-banner", 760, 480, of: v) { _ in select(m, Self.long) }
        try await shot("10-long-wide", 1400, 800, .dark, of: v) { _ in select(m, Self.long) }
        try await shot("10-long-largest", 900, 660, size: .largest, of: v) { _ in select(m, Self.long) }
    }

    func testEmpty() async throws {
        let m = try await opened()
        try await shot("17-empty-vault", of: await window(m))
        try await shot("17-empty-vault-minimum", 760, 480, .dark, of: await window(m))
    }

    /// Sheets are windows of their own, which would appear on the screen, so each is drawn alone.
    private func sheet(_ name: String, _ look: Look = .light, room: CGFloat = 576, size: TextSize = .normal, h: CGFloat? = nil, _ v: some View, then: (NSWindow) async throws -> Void = { _ in }) async throws {
        let all = v.environment(\.room, room).background(Color(nsColor: .windowBackgroundColor))
        let fit = NSHostingView(rootView: all.environment(\.zoom, size.zoom)).fittingSize
        try await shot(name, max(fit.width, 100), h ?? max(fit.height, 100), look, size: size, tools: false, of: all.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top), then: then)
    }

    func testSheets() async throws {
        let (m, painted) = try await vault()
        await m.start()
        for look in [Look.light, .dark] { try await sheet("20-add-login", look, h: 560, EditorSheet(model: m)) }
        try await sheet("20-add-login-made", h: 576, EditorSheet(model: m)) { w in
            // From the first field on.
            w.selectNextKeyView(nil)
            if let f = all(NSTextField.self, in: w.contentView!).first(where: { $0.placeholderString == "https://example.com" }) { w.makeFirstResponder(f) }
            type("https://shop.example.com", in: w)
            press("新しく作る", in: w)
        }
        try await sheet("21-add-minimum", room: 436, h: 436, EditorSheet(model: m, name: "図書館"))
        for title in ["Example Mail", "自宅サーバー", "旅行の予約番号", "新しいノートPC"] {
            let item = m.items.first { $0.title == title }!
            try await sheet("22-edit-\(item.kind)\(item.onlyPasskey ? "-passkey" : "")", h: 576, EditorSheet(model: m, item: item))
            try await sheet("25-delete-\(item.kind)\(item.onlyPasskey ? "-passkey" : "")", h: 300, AskPage(title: L("Delete “\(item.title)”?"), text: item.lostByDeleting, danger: L("Delete for Good"), safe: L("Cancel")) {})
        }
        let mail = m.items.first { $0.title == "Example Mail" }!
        try await sheet("22-edit-removing", h: 576, EditorSheet(model: m, item: mail)) { w in
            for name in [L("Delete \(L("Code"))"), L("Delete \(L("Passkey"))"), L("Change \(L("Password"))"), L("Change \(L("Notes"))")] { press(name, in: w) }
        }
        try await sheet("23-edit-conflict", h: 576, EditorSheet(model: m, item: mail)) { w in
            var other = Draft(mail)
            other.username = "someone"
            try await m.edit(mail, other.patch)
            if let f = all(NSTextField.self, in: w.contentView!).first(where: { $0.stringValue == "Example Mail" }) { w.makeFirstResponder(f) }
            type("x", in: w)
            try await Task.sleep(for: .milliseconds(200))
            press("保存", in: w)
            try await Task.sleep(for: .milliseconds(1500))
        }
        let place = root.appending(path: "Gluon-2026-12-27-101500.gluonbackup")
        try await sheet("55-backup", h: nil, BackupSheet(model: m))
        await whole(m, painted) // locks, which empties every job
        let made = Job(.backup, m)
        made.entry.text = password
        await made.backUp(to: place)
        XCTAssertEqual(made.page, .done)
        try await sheet("56-backup-done", h: nil, BackupSheet(model: m, job: made))
        let read = Job(.verify, m)
        try await sheet("57-verify", h: nil, VerifySheet(model: m, job: read)) { w in
            XCTAssertFalse(w.preventsApplicationTerminationWhenModal, "nothing is lost here, so the app may quit")
        }
        try await sheet("57-editor-keeps-open", h: nil, EditorSheet(model: m)) { w in
            XCTAssertTrue(w.preventsApplicationTerminationWhenModal, "what was typed here would be lost")
        }
        read.entry.text = password
        try await sheet("57-verify-no-file", h: nil, VerifySheet(model: m, job: read))
        read.choose(place)
        read.entry.text = password
        await read.next()
        XCTAssertEqual(read.page, .done)
        try await sheet("58-verify-done", h: nil, VerifySheet(model: m, job: read))
        try await sheet("92-large-text-editor-minimum", room: 616, size: .largest, h: 616, EditorSheet(model: m))
        try await sheet("26-discard", .dark, h: 200, AskPage(title: L("Discard what you typed?"), text: L("It has not been saved yet."), danger: L("Discard"), safe: L("Keep Editing")) {})
    }

    /// Rules, keys and `vlt`.
    func testUse() async throws {
        let m = try await opened(promptLimit: .seconds(60))
        let secret = "dummy-Zx7Kq2mVt9RbZ4wLsP3n"
        try await m.add(.token, patch(kind: .token, "Sample Deploy Token", site: "https://api.example.com", field: "環境", secret: secret).1, request: UUID())
        try await m.add(.login, patch("青空銀行（ダミー）", "hanako", secret: secret).1, request: UUID())
        let odd = "--it's $(名前) `x` " + String(repeating: "とても長い", count: 8)
        try await m.add(.token, patch(kind: .token, odd, secret: secret).1, request: UUID())
        try await m.makeSSHKey(title: "Git署名用の鍵")
        func item(_ title: String) -> Item { m.items.first { $0.title == title }! }
        let v = await window(m)
        func page(_ name: String, _ title: String, _ w: CGFloat = 960, _ h: CGFloat = 900, _ look: Look = .light, size: TextSize = .normal, then: (NSWindow) async throws -> Void = { _ in }) async throws {
            try await shot(name, w, h, look, size: size, of: v) { w in
                m.selection = nil
                m.selection = item(title).id
                try await then(w)
            }
        }
        try await page("14-git-key", "Git署名用の鍵")
        try await page("13-token-no-rule", "Sample Deploy Token")
        for look in [Look.light, .dark] { try await sheet("28-git-steps", look, room: 900, GitSheet(model: m, item: item("Git署名用の鍵"))) }
        try await sheet("28-git-steps-minimum", room: 436, h: 436, GitSheet(model: m, item: item("Git署名用の鍵")))
        try await sheet("27-rule-git", .light, RuleSheet(model: m, item: item("Git署名用の鍵")))
        let http = { RuleSheet(model: m, item: item("Sample Deploy Token")) }
        for look in [Look.light, .dark] { try await sheet("27-rule-http", look, http()) }
        try await sheet("27-rule-http-minimum", room: 436, h: 436, http())
        try await sheet("27-rule-http-largest", room: 616, size: .largest, h: 616, http())
        try await sheet("27-rule-http-more", room: 900, h: 760, http()) { w in press("詳しい設定", in: w) }
        try await sheet("27-rule-http-more-largest", room: 1300, size: .largest, h: 1160, http()) { w in press("詳しい設定", in: w) }
        try await sheet("27-rule-http-slips", room: 900, h: 760, http()) { w in
            for (hint, text) in [(L("Example: status"), "status"), ("api.example.com", "https://api.example.com/"), ("/v1/me", "/v1/me?x=1")] {
                w.makeFirstResponder(try XCTUnwrap(all(NSTextField.self, in: w.contentView!).first { $0.placeholderString == hint }))
                (w.firstResponder as? NSTextView)?.selectAll(nil)
                type(text, in: w)
                try await Task.sleep(for: .milliseconds(200))
            }
            press("保存", in: w)
        }
        try await sheet("27-rule-long-name", .light, RuleSheet(model: m, item: item(odd)))
        for size in [TextSize.normal, .largest] { try await sheet("24-make-key-\(size)", size: size, MakeKeySheet(model: m)) }
        for look in [Look.light, .dark] { try await sheet("29-terminal", look, room: 900, TerminalSheet(model: m, helpers: "/Applications/Gluon.app/Contents/Helpers")) }
        try await sheet("29-terminal-largest", room: 616, size: .largest, h: 616, TerminalSheet(model: m, helpers: "/Applications/Gluon.app/Contents/Helpers"))

        try await m.allow(Rule(name: "Git", allows: .signGit), for: item("Git署名用の鍵"))
        try await m.allow(Rule(name: "status", allows: .http(.init(host: "api.example.com", path: "/v1/*"))), for: item("Sample Deploy Token"))
        try await m.allow(Rule(name: "デプロイ", perHour: 10, allows: .http(.init(host: "api.example.com", port: 8443, methods: [.post, .delete], path: "/v1/deploys", auth: .header("X-Api-Key"), maxBody: 1024 * 1024))), for: item("Sample Deploy Token"))
        let name = "--it's $(x) \u{202E}" + String(repeating: "長", count: 40)
        for n in [name, String(name.visible.prefix(59))] {
            try await m.allow(Rule(name: n, allows: .http(.init(host: String(repeating: "long-name.", count: 9) + "example", methods: Set(Rule.Http.Method.allCases), path: "/" + String(repeating: "a", count: 97) + "/*"))), for: item(odd))
        }
        for look in [Look.light, .dark] {
            try await page("14-git-key-allowed", "Git署名用の鍵", 960, 900, look)
            try await page("13-token-rules", "Sample Deploy Token", 960, 1100, look)
        }
        try await page("13-token-rules-minimum", "Sample Deploy Token", 760, 480)
        try await page("13-token-rules-minimum-told", "Sample Deploy Token", 760, 480) { w in
            try await Task.sleep(for: .milliseconds(300))
            let scrolls = all(NSScrollView.self, in: w.contentView!)
            let long = try XCTUnwrap(scrolls.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
            long.contentView.scroll(to: .init(x: 0, y: 420))
            long.reflectScrolledClipView(long.contentView)
            m.asking.say("トークンの指し方をコピーしました")
        }
        try await page("13-token-rules-largest", "Sample Deploy Token", 900, 1500, size: .largest)
        try await page("13-token-hostile", odd, 760, 1500)
        let saved = { item("Sample Deploy Token").rules[0] }
        let changing = { RuleSheet(model: m, item: item("Sample Deploy Token"), rule: saved()) }
        rig.touch.owner = .no
        try await sheet("27-rule-changed-no", h: 576, changing()) { w in
            w.makeFirstResponder(try XCTUnwrap(all(NSTextField.self, in: w.contentView!).first { $0.stringValue == "120" }))
            (w.firstResponder as? NSTextView)?.selectAll(nil)
            type("5", in: w)
            try await Task.sleep(for: .milliseconds(200))
            press("保存", in: w)
        }
        rig.touch.owner = .yes
        try await sheet("27-rule-changed-conflict", h: 576, changing()) { w in
            w.makeFirstResponder(try XCTUnwrap(all(NSTextField.self, in: w.contentView!).first { $0.stringValue == "120" }))
            (w.firstResponder as? NSTextView)?.selectAll(nil)
            type("5", in: w)
            var other = saved()
            other.name = "status"
            try await m.allow(other, for: item("Sample Deploy Token"))
            press("保存", in: w)
        }
        try await sheet("22-edit-with-rules", h: 576, EditorSheet(model: m, item: item("Sample Deploy Token")))

        let (new, fill, vlt) = (FillClient.NewPasskey(site: "example.com", userName: "hanako", userHandle: Data([1]), excluded: [], algorithms: [-7]), FillClient(rig.transport(as: .autofill)), CLIClient(rig.transport(as: .cli)))
        for _ in 0..<2 {
            _ = try await background { try fill.create(new) }
            rig.clock.advance(.seconds(301))
        }
        await eventually { m.items.contains { $0.title == "example.com 2" } }
        try await page("15-passkey-twins", "example.com 2", 960, 620)
        try await sheet("25-delete-twin", h: 340, AskPage(title: L("Delete “\("example.com 2")”?"), text: item("example.com 2").lostByDeleting, danger: L("Delete for Good"), safe: L("Cancel")) {})

        func activity(_ name: String, _ look: Look = .light, size: TextSize = .normal) async throws {
            try await shot(name, 560 * size.zoom, 480 * size.zoom, look, size: size, tools: false, of: SettingsPage(height: 480) { ActivitySettings(model: m) }.tint(nil as Color?).background(Color(nsColor: .windowBackgroundColor)))
        }
        try await activity("73-settings-activity-empty")
        for r in ["op://Gluon/Sample Deploy Token/credential", "op://Gluon/ない/credential"] { _ = try? await background { try vlt.read(r) } }
        _ = try? await background { try vlt.http(.init(rule: "status", method: "POST", target: "/v1/x", headers: [])) }
        _ = try? await background { try vlt.http(.init(rule: String(name.visible.prefix(59)), method: "GET", target: "/x", headers: [])) }
        for look in [Look.light, .dark] { try await activity("73-settings-activity", look) }
        try await activity("73-settings-activity-largest", size: .largest)
        await m.locked()
        try await activity("73-settings-activity-locked")
    }

    // MARK: Around the vault

    /// The painted damage is in the way of some jobs.
    private func whole(_ m: AppModel, _ painted: Painted) async {
        painted.extra.withLock { $0 = false }
        await m.start()
    }

    private func jobShot(_ name: String, _ m: AppModel, _ w: CGFloat = 960, _ h: CGFloat = 620, _ look: Look = .light, size: TextSize = .normal, setup: AgentSetup? = nil, then: (NSWindow) async throws -> Void = { _ in }) async throws {
        let ready = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        if setup == nil { await ready.look() }
        try await shot(name, w, h, look, size: size, of: RootView(model: m, setup: setup ?? ready), then: then)
    }
    private struct Waiting: Registration {
        var status: Registered { .waiting }
        func register() throws {}
        func unregister() async throws {}
        func openSettings() {}
    }

    /// Every page in both looks, and where there is the least room for the largest letters.
    private func looks(_ name: String, _ m: AppModel, then: (NSWindow) async throws -> Void = { _ in }) async throws {
        for look in [Look.light, .dark] { try await jobShot(name, m, 960, 620, look, then: then) }
        try await jobShot(name + "-minimum", m, 760, 480, then: then)
        try await jobShot(name + "-largest", m, 900, 660, size: .largest, then: then)
    }
    private func save(_ j: Job, _ name: String) async {
        await j.save(to: root.appending(path: name), draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) })
    }

    func testFirstRun() async throws {
        let waiting = AgentSetup(Waiting(), signed: true, placed: true, greet: {})
        await waiting.look()
        let before = AppModel(newRig().transport())
        await before.follow(waiting)
        for look in [Look.light, .dark] { try await jobShot("31-first-allow", before, 960, 620, look, setup: waiting) }
        try await jobShot("31-first-allow-largest", before, 900, 660, size: .largest, setup: waiting)
        let m = AppModel(rig.transport())
        m.readingTime = .zero
        await m.start()
        let j = m.job!
        try await looks("30-first-password", m)
        j.password = "dummy1234"
        try await jobShot("32-first-weak", m)
        j.password = "gravel-cobalt-yodel-spinning-unwed-pancake"
        await eventually { j.ready }
        try await looks("33-first-good", m)
        await j.next()
        try await looks("34-first-code", m)
        await j.show()
        try await looks("35-first-by-hand", m)
        j.hide()
        await save(j, "Gluon復旧コード-2026-12-28-101500.pdf")
        try await looks("36-first-open", m)
        m.savedCode = nil
        try await jobShot("36-first-open-later", m)
        // As it comes out of the printer. The code is of a vault that is gone in a moment.
        guard let folder, let page = RecoveryPage.make("VLT1-" + (0..<11).map { "DMY\($0 % 10)A" }.joined(separator: "-") + "-XYZ") else { return }
        try page.write(to: folder.appending(path: "37-recovery-page.pdf"))
    }

    func testJobs() async throws {
        let (m, painted) = try await vault()
        await whole(m, painted)
        try await looks("19-first-steps", m)
        try await jobShot("19-no-code", m) { _ in m.selection = m.items[0].id }
        m.begin(.recovery)
        var j = m.job!
        try await jobShot("50-recovery-start", m)
        j.entry.text = password
        await j.next()
        try await looks("51-recovery-save", m)
        await j.print { _ in true }
        try await jobShot("52-recovery-printed", m)
        await save(j, "Gluon復旧コード-2026-12-28-101500.pdf")
        try await looks("53-recovery-done", m)
        j.stop()

        m.begin(.rotation)
        j = m.job!
        try await looks("54-replace-start", m)
        j.entry.text = password
        await j.next()
        try await jobShot("54-replace-new-minimum", m, 760, 480)
        j.password = other
        await eventually { j.ready }
        await j.next()
        try await jobShot("54-replace-save", m)
        await save(j, "Gluon復旧コード-2026-12-28-102000.pdf")
        try await jobShot("54-replace-last", m)
        j.stop()
        m.begin(.importing)
        try await jobShot("59-import-start", m)
        let file = root.appending(path: "dummy-export.1pux")
        try export(file)
        await m.job!.readExport(file)
        XCTAssertNil(m.job?.problem)
        try await looks("59-import-choose", m) { _ in m.job!.chosen = [] }
        m.job!.chosen = [1, 3]
        try await jobShot("59-import-chosen", m)
        await m.job!.next()
        try await jobShot("59-import-done", m)
        m.job?.stop()
        // The same sites once more, now from a browser, with a row that cannot be read.
        let csv = root.appending(path: "dummy-passwords.csv")
        let rows = (0..<6).map { "Example \($0),https://\($0 < 2 ? "" : "\($0 % 5).")example.com/,me,dummy,\n" }.joined()
        try Data(("name,url,username,password,note\n" + rows + "broken\n").utf8).write(to: csv)
        m.begin(.importing)
        await m.job!.readExport(csv)
        XCTAssertNil(m.job?.problem)
        m.job!.chosen = [2]
        try await looks("59-import-csv", m)
        m.job?.stop()
    }
    /// What 1Password writes, with nothing real in it.
    private func export(_ to: URL) throws {
        func item(_ i: Int, archived: Bool = false) -> [String: Any] {
            ["uuid": "dummy\(i)", "state": archived ? "archived" : "active", "categoryUuid": "001", "favIndex": i % 3 == 0 ? 1 : 0,
             "overview": ["title": "Example \(i)", "url": "https://example.com", "tags": i % 4 == 0 ? ["dummy"] : []],
             "details": [
                "loginFields": [["designation": "username", "value": "me"], ["designation": "password", "value": "dummy"]], "notesPlain": "",
                "sections": [], "passwordHistory": i % 2 == 0 ? [["value": "old", "time": 1]] : []]]
        }
        let all: [String: Any] = ["accounts": [["vaults": [["items": (1...12).map { item($0, archived: $0 > 10) }]]]]]
        let data = root.appending(path: "export.data")
        try JSONSerialization.data(withJSONObject: all).write(to: data)
        let zip = Process()
        zip.executableURL = URL(filePath: "/usr/bin/zip")
        zip.arguments = ["-jq", to.path, data.path]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
    }

    /// A page without the window's own root, which puts the same around it.
    private func bare(_ v: some View) -> some View { VStack(spacing: 0) { TrialNotice(); v.frame(maxWidth: .infinity, maxHeight: .infinity) }.styled(.body) }

    func testTrouble() async throws {
        let (m, painted) = try await vault()
        let place = root.appending(path: "Gluon-2026-12-20-140500.gluonbackup")
        await whole(m, painted)
        let b = Job(.backup, m)
        b.entry.text = password
        await b.backUp(to: place)
        await m.locked()
        try await shot("43-cannot-open", of: bare(CannotOpenPage(model: m, useCode: {}, back: {})))
        m.begin(.restore)
        let r = m.job!
        r.choose(place)
        r.entry.text = "wrong"
        try await jobShot("46-restore-check", m) { _ in await r.next() }
        r.entry.text = password
        await r.next()
        try await jobShot("47-restore-found", m)
        await r.next()
        r.password = other
        await eventually { r.ready }
        try await jobShot("47-restore-password", m)
        await r.next()
        try await jobShot("47-restore-save", m)
        r.later()
        try await jobShot("47-restore-done", m)
        r.stop()
        await m.locked()
        m.begin(.startOver)
        try await looks("48-start-over", m)
        m.job!.stop()
        let ready = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        for (name, why) in [("60-unreachable", Failure.unreachable), ("60-impostor", .impostor), ("60-outdated", .outdated), ("60-unsigned", .unsigned), ("62-disk", .storage), ("62-busy", .busy)] {
            try await shot(name, of: bare(UnreachablePage(why: why, setup: ready, retry: {}, again: {})))
        }
        let off = AgentSetup(Waiting(), signed: true, placed: true, worked: true, greet: {})
        await off.look()
        for look in [Look.light, .dark] { try await shot("61-not-allowed", 960, 620, look, of: bare(NotAllowedPage(setup: off))) }
        let wrong = AgentSetup(Waiting(), signed: true, placed: false, greet: {})
        await wrong.look()
        try await shot("61-misplaced", of: bare(NotAllowedPage(setup: wrong)))
        try loseTheNote()
        await assertThrows(.anchorMissing) { try await m.unlock(.password(other)) }
        for look in [Look.light, .dark] { try await jobShot("40-stopped", m, 960, 700, look) }
        try await jobShot("40-stopped-minimum", m, 760, 480)
        try await jobShot("41-stopped-largest", m, 900, 660, size: .largest)
        let j = Job(.rescue, m)
        j.entry.text = other
        await j.examine(try await m.rescuable()[0])
        try await jobShot("45-rescue-found", m)
        j.stop()
        await m.locked()
        // Its file is gone.
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await shot("42-file-missing", of: bare(StoppedPage(model: m)))
    }

    private static func kept(_ failure: Failure? = nil, folder: String? = nil, last: Date? = Date(timeIntervalSince1970: 1_798_300_000), late: Bool = false, old: [String] = []) -> Backups {
        Backups(folder: folder ?? "/Users/hanako/Library/Application Support/com.quantum-box.gluon-dev.backups", isUsual: folder == nil, last: last, items: 7, failure: failure, isLate: late, old: old)
    }

    func testBackups() async throws {
        let (m, painted) = try await vault()
        let v = await window(m)
        func page(_ name: String, _ b: Backups, _ look: Look = .light, size: TextSize = .normal) async throws {
            painted.backups.withLock { $0 = b }
            await m.refreshBackups()
            let page = SettingsPage(height: 600) { BackupSettings(model: m) }
            try await shot(name, 560 * size.zoom, 600 * size.zoom, look, size: size, tools: false, of: page.tint(nil as Color?).background(Color(nsColor: .windowBackgroundColor)))
        }
        for look in [Look.light, .dark] { try await page("73-settings-backups", Self.kept(), look) }
        try await page("73-settings-backups-largest", Self.kept(), size: .largest)
        try await page("73-settings-backups-none", Self.kept(last: nil))
        try await page("73-settings-backups-failing", Self.kept(.notFound, folder: "/Volumes/バックアップ用のディスク/Gluon"))
        try await page("73-settings-backups-old", Self.kept(old: ["/Volumes/バックアップ用のディスク/Gluon"]))
        try await page("73-settings-backups-damaged", Self.kept(.integrityFailure))
        try await shot("09-backup-banner", of: v) { _ in select(m, "Example Mail") }
        try await shot("09-backup-banner-minimum", 760, 480, .dark, of: v) { _ in select(m, "Example Mail") }
    }

    func testOtherVersions() async throws {
        for (name, kind) in [("49-trial", "trial"), ("49-newer", "later")] {
            _ = try await lay(kind)
            let m = AppModel(newRig().transport())
            await m.start()
            if kind == "later" { await assertThrows(.unsupportedFormat) { try await m.unlock(.password("dummy vector password")) } }
            for look in [Look.light, .dark] { try await jobShot(name, m, 960, 620, look) }
            try await jobShot(name + "-minimum", m, 760, 480)
            try await jobShot(name + "-largest", m, 900, 660, size: .largest)
        }
    }

    func testAround() async throws {
        let (m, _) = try await vault()
        await m.refreshRules()
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        let chrome = root.appending(path: "Chrome")
        try FileManager.default.createDirectory(at: chrome, withIntermediateDirectories: true)
        let page = ChromePage(ChromeSetup(app: URL(filePath: "/Applications/Gluon.app"), chrome: chrome))
        func alone(_ name: String, _ w: CGFloat, _ h: CGFloat, _ look: Look = .light, size: TextSize = .normal, _ v: some View) async throws {
            try await shot(name, w, h, look, size: size, tools: false, of: v.tint(nil as Color?).background(Color(nsColor: .windowBackgroundColor)))
        }
        let far = Runout(Date(timeIntervalSince1970: 4_000_000_000)), over = Runout(Date(timeIntervalSince1970: 1_700_000_000)), near = Runout(.now + 12 * 86400)
        for look in [Look.light, .dark] {
            try await alone("70-settings-general", 560, 380, look, SettingsPage { GeneralSettings(model: m, setup: setup, runout: far) })
            try await alone("70-settings-general-near", 560, 440, look, SettingsPage(height: 440) { GeneralSettings(model: m, setup: setup, runout: near) })
            try await shot("70-window-near", 960, 620, look, of: RootView(model: m, setup: setup, runout: near))
            m.quick.begin()
            try await alone("80-quick", 560, 400, look, QuickSearch(model: m, acts: QuickActs(model: m)))
            try await alone("80-quick-found", 560, 400, look, QuickSearch(model: m, acts: QuickActs(model: m)).task { m.quick.search = "mail" })
            m.quick.begin()
            m.quick.show(.init(site: "mail.example.com", items: Set(m.items.filter { $0.title.contains("Mail") }.map(\.id))))
            try await alone("80-quick-page", 560, 400, look, QuickSearch(model: m, acts: QuickActs(model: m)))
            m.quick.show(.init(site: "nowhere.example.com", items: []))
            try await alone("80-quick-page-none", 560, 400, look, QuickSearch(model: m, acts: QuickActs(model: m)))
            m.quick.begin()
            try await alone("71-settings-lock", 560, 380, look, SettingsPage { LockSettings(model: m) })
            try await alone("72-settings-browsers", 560, 1460, look, SettingsPage(height: 1460) { BrowserSettings(chrome: page, suggestions: Suggestions(m, NoSuggestions()), placed: true) })
        }
        // As with a phone, which this vault has not.
        for (name, phone) in [("none", nil), ("added", PhoneState(possible: true, name: "Pixel 11", opens: true)), ("later", PhoneState(possible: true, name: "Pixel 11", opens: false))] {
            try await alone("73-settings-phone-\(name)", 560, 420, .light, SettingsPage(height: 420) { PhoneSettings(model: m, showing: phone ?? PhoneState(possible: true, name: nil, opens: false)) })
        }
        try await alone("74-pair", 460, 460, .light, PairSheet(model: m, code: Pair(relay: URL(string: "https://relay.example.workers.dev")!).code))
        let devices = [(1, true), (2, false)].map { SyncState.Device(id: Data(repeating: 0x3A * UInt8($0.0), count: 32), manages: true, isThis: $0.1) }
        for (name, sync) in [
            ("off", SyncState(possible: true)), ("waiting", SyncState(possible: true, situation: .waiting)), ("on", SyncState(possible: true, situation: .on, devices: devices, last: .now)),
            ("trouble", SyncState(possible: true, situation: .on, devices: devices, trouble: .syncUnreachable, conflicts: m.items.prefix(1).map(\.id), left: 1, used: 85)),
        ] { try await alone("75-settings-devices-\(name)", 560, 620, .light, SettingsPage(height: 620) { SyncSettings(model: m, showing: sync) }) }
        let key = "GSK0-ABCDE-FGHJK-MNPQR-STVWX-YZ012-34567-89"
        for (name, state) in [("ready", SyncState.Key.ready), ("waiting", .waiting), ("elsewhere", .elsewhere)] {
            let all = devices + [SyncState.Device(id: Data(repeating: 0x51, count: 32), manages: false, isThis: false, byKey: true)]
            try await alone("75-settings-key-\(name)", 560, 760, .light, SettingsPage(height: 760) { SyncSettings(model: m, showing: SyncState(possible: true, situation: .on, devices: all, last: .now, key: state)) })
        }
        try await alone("76-key-make", 480, 420, .light, MakeSecretKeySheet(model: m))
        try await alone("76-key-show", 460, 480, .light, KeySheet(model: m, code: key))
        try await alone("76-key-enter", 480, 400, .light, EnterKeySheet(model: m))
        if let page = KeyPage.make(key).flatMap(NSImage.init(data:)) { try await alone("76-key-page", 595, 842, .light, Image(nsImage: page)) }
        XCTAssertEqual(KeyPage.make(key).flatMap(KeyPage.code(in:)), key)
        try await alone("76-invite", 460, 560, .light, InviteSheet(model: m, code: SyncCode.text(Data(repeating: 7, count: 65))))
        try await alone("76-digits", 460, 320, .light, InviteSheet(model: m, digits: "123456"))
        try await alone("76-answers", 460, 400, .light, InviteSheet(model: m, digits: "123456", phone: true))
        try await alone("77-join", 460, 320, .light, JoinSheet(model: m))
        let known = Sharing(
            people: [("Hanako", true), ("Taro", false)].enumerated().map { Sharing.Person(id: Data(repeating: UInt8($0), count: 32), name: $1.0, isIn: $1.1) },
            given: m.items.prefix(1).map { Sharing.Share(item: $0.id, person: Data(repeating: 0, count: 32), role: .reads, programs: true) },
            givenSpaces: [.init(space: "work", person: Data(repeating: 0, count: 32), role: .changes)])
        try await alone("78-settings-people", 560, 760, .light, SettingsPage(height: 760) { SyncSettings(model: m, showing: SyncState(possible: true, situation: .on, devices: devices, last: .now), people: known) })
        try await alone("78-person-code", 460, 560, .light, InviteSheet(model: m, kind: .person, code: SyncCode.text(Data(repeating: 7, count: 65), .person)))
        try await alone("78-person-digits", 460, 480, .light, InviteSheet(model: m, kind: .person, digits: "123456"))
        try await alone("78-person-enter", 460, 320, .light, JoinSheet(model: m, kind: .person))
        try await alone("79-share-vault", 520, 560, .light, ShareSpaceSheet(model: m, desk: Desk(m), space: Space(id: "work", name: "Work"), sharing: known) {})
        if let item = m.items.first {
            try await alone("79-share", 520, 420, .light, ShareSheet(model: m, item: item, sharing: known) {})
            try await alone("79-share-nobody", 520, 260, .light, ShareSheet(model: m, item: item) {})
            try await alone("79-shared", 560, 200, .light, ShareSection(model: m, desk: Desk(m), item: item, sharing: known).padding(24))
        }
        try await alone("70-settings-general-largest", 560 * TextSize.largest.zoom, 380 * TextSize.largest.zoom, size: .largest, SettingsPage { GeneralSettings(model: m, setup: setup, runout: near) })
        try await shot("70-window-over-largest", TextSize.largest.least.width, TextSize.largest.least.height, size: .largest, of: RootView(model: m, setup: setup, runout: over))
        try await alone("71-settings-lock-largest", 560 * TextSize.largest.zoom, 380 * TextSize.largest.zoom, size: .largest, SettingsPage { LockSettings(model: m) })

        try await alone("72-settings-browsers-largest", 560 * TextSize.largest.zoom, 1500 * TextSize.largest.zoom, size: .largest, SettingsPage(height: 1500) { BrowserSettings(chrome: page, suggestions: Suggestions(m, NoSuggestions()), placed: true) })

        let mail = FillClient.Page.address("https://mail.example.com")
        try await m.add(login("Example Mail 2", site: "https://mail.example.com"))
        for (name, look, wanted, target, locked) in [
            ("85-fill-choices", Look.light, Wanted.password, mail, false), ("85-fill-choices", .dark, .password, mail, false),
            ("86-fill-nothing", .light, .code, .address("https://nothing.example.org"), false), ("87-fill-locked", .light, .password, mail, true),
        ] {
            if locked { await m.locked() }
            let fill = FillModel { FillClient(self.rig.transport(as: .autofill)) }
            fill.start(.fill(wanted, target)) { _ in }
            await eventually { fill.step != .looking }
            try await alone(name, 460, 340, look, FillView(model: fill) {})
        }
        // The same sheet for passkeys.
        let (login, new) = (FillClient.Login(site: "example.com", hash: Data(count: 32), allowed: []), FillClient.NewPasskey(site: "example.com", userName: "hanako", userHandle: Data([1]), excluded: [], algorithms: [-7]))
        for (name, look, ask) in [("87-passkey-locked", Look.light, FillModel.Ask.signIn(login, orAt: mail)), ("88-passkey-offer", .light, .create(new)), ("88-passkey-offer", .dark, .create(new)), ("89-passkey-choices", .light, .signIn(login, orAt: mail))] {
            if name.hasPrefix("89") {
                try await m.unlock(.password(password))
                _ = try await background { [transport = rig.transport(as: .autofill)] in try FillClient(transport).create(new) }
            }
            let fill = FillModel { FillClient(self.rig.transport(as: .autofill)) }
            fill.start(ask) { _ in }
            await eventually { fill.step != .looking }
            try await alone(name, 460, 340, look, FillView(model: fill) {})
        }
        for look in [Look.light, .dark] { try picker(look) }
    }

    /// Where text is longer or larger than anybody planned.
    func testExtremes() async throws {
        let (m, painted) = try await vault()
        let name = String(repeating: "とても長い名前の項目", count: 12)
        let all = [patch(name, "a\u{202E}gpj.exe"), patch("\u{200B}\u{200B}", "hanako")]
        for (_, p) in all { try await m.add(p) }
        let long = try XCTUnwrap(m.items.first { $0.title == name })
        func alone(_ name: String, _ w: CGFloat, _ h: CGFloat, size: TextSize = .normal, _ v: some View) async throws {
            try await shot(name, w, h, .light, size: size, tools: false, of: v)
        }
        try await alone("95-long-name-delete", 340, 260, AskPage(title: L("Delete “\(long.shortName)”?"), text: long.lostByDeleting, danger: L("Delete for Good"), safe: L("Cancel")) {})
        try await alone("95-long-name-edit", 580, 560, EditorSheet(model: m, item: long))
        try await alone("95-add-largest", 780, 700, size: .largest, EditorSheet(model: m))
        m.selection = m.items.first { $0.name == L("No Name") }?.id
        try await shot("95-no-name", 960, 620, .light, of: await window(m))
        m.search = String(repeating: "見つからない言葉", count: 20)
        try await shot("95-long-search", 760, 480, .light, of: await window(m))
        try await shot("95-long-search-largest", 900, 660, .light, size: .largest, of: await window(m))
        m.search = ""
        await whole(m, painted)
        painted.status.withLock { $0 = Status.interrupted.rawValue }
        await m.start()
        try await jobShot("95-banner-largest", m, 900, 660, .dark, size: .largest)
        painted.status.withLock { $0 = nil }
        await m.start()
        await m.locked()
        m.begin(.startOver)
        try await jobShot("95-start-over-largest", m, 900, 660, .dark, size: .largest)
    }
    private func picker(_ look: Look) throws {
        guard let folder else { return }
        let view = questionPanel(look == .dark)
        view.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = view.bounds.size
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: rep.size).fill()
            NSGraphicsContext.restoreGraphicsState()
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appending(path: "88-picker-\(look.rawValue).png"))
    }
}

private extension AppModel {
    func add(_ p: Patch) async throws { try await add(.login, p, request: UUID()) }
}
