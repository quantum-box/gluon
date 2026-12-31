import AppKit
import GluonCore
import SwiftUI

/// Finds an item and copies from it without leaving the app that the owner is in: the window takes the keyboard,
/// but that app stays in front and gets it back.
@MainActor final class QuickPanel: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let reach: @MainActor () async -> Void
    private let openGluon: @MainActor () -> Void
    private var panel: Panel?

    init(_ model: AppModel, reach: @escaping @MainActor () async -> Void, openGluon: @escaping @MainActor () -> Void) {
        (self.model, self.reach, self.openGluon) = (model, reach, openGluon)
    }

    /// The same keys close it again.
    func toggle() { if panel?.isVisible == true { close() } else { open() } }

    private func open() {
        let p = panel ?? make()
        panel = p
        let acts = QuickActs(model: model, close: { [weak self] in self?.close() }, front: { [weak p] in p?.makeKeyAndOrderFront(nil) }, openGluon: { [weak self] in
            self?.close()
            self?.openGluon()
        })
        model.quick.begin()
        // A new view each time: nothing that was typed stays, and the field takes the keyboard.
        let view = NSHostingView(rootView: QuickSearch(model: model, acts: acts, reach: reach).guarded().scaled())
        (p.contentView, p.act) = (view, acts.press)
        p.setContentSize(view.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            // Above the middle, where it covers less of what the owner is looking at.
            p.setFrameOrigin(.init(x: screen.midX - p.frame.width / 2, y: max(screen.minY, screen.minY + screen.height * 0.8 - p.frame.height)))
        }
        p.makeKeyAndOrderFront(nil)
    }

    private func close() {
        model.quick.end()
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    private func make() -> Panel {
        let p = Panel(contentRect: .zero, styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: true)
        p.title = L("Search")
        (p.titleVisibility, p.titlebarAppearsTransparent, p.isMovableByWindowBackground) = (.hidden, true, true)
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { p.standardWindowButton(b)?.isHidden = true }
        (p.level, p.hidesOnDeactivate, p.isReleasedWhenClosed, p.isRestorable) = (.floating, false, false, false)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.delegate = self
        p.cancel = { [weak self] in self?.close() }
        return p
    }

    /// Going elsewhere closes it, but not the agent's question, which takes the keyboard too.
    func windowDidResignKey(_ n: Notification) {
        guard panel?.isVisible == true, !model.quick.asking.waiting, !model.working else { return }
        close()
    }

    private final class Panel: NSPanel {
        var act: (NSEvent) -> Bool = { _ in false }
        var cancel: () -> Void = {}
        override var canBecomeKey: Bool { true }
        /// Before the menus, whose same keys mean the item in the window.
        override func performKeyEquivalent(with event: NSEvent) -> Bool { act(event) || super.performKeyEquivalent(with: event) }
        override func cancelOperation(_ sender: Any?) { cancel() }
    }
}

/// What the keys and the buttons of the search do. The keys are those of the menu “Item”.
@MainActor struct QuickActs {
    let model: AppModel
    var close: @MainActor () -> Void = {}
    /// Back to the keyboard after the agent's question.
    var front: @MainActor () -> Void = {}
    var openGluon: @MainActor () -> Void = {}
    private var quick: Quick { model.quick }

    init(model: AppModel, close: @escaping @MainActor () -> Void = {}, front: @escaping @MainActor () -> Void = {}, openGluon: @escaping @MainActor () -> Void = {}) {
        (self.model, self.close, self.front, self.openGluon) = (model, close, front, openGluon)
    }

    func press(_ e: NSEvent) -> Bool {
        guard e.type == .keyDown, !e.isARepeat, model.phase == .open else { return false }
        switch (e.modifierFlags.intersection([.command, .shift, .option, .control]), e.charactersIgnoringModifiers?.lowercased()) {
        case ([.command, .shift], "c"): copyMain()
        case ([.command, .option], "c"): copyCode()
        case ([.command, .shift], "u"): copyUsername()
        case (.command, "o"): openSite()
        case (.command, "l"):
            model.lock()
            close()
        default: return false
        }
        return true
    }

    func doMain() {
        if quick.fits { return finish { await quick.fill() } }
        switch quick.main {
        case .copy(let part): copy(part)
        case .copyCode: copyCode()
        case .copyPublicKey: if let item = quick.selected, let key = item.publicKey { put(key, item) }
        case .show, nil: break
        }
    }
    func copyMain() { if let part = mainPart { copy(part) } }
    func copyCode() { finish { await quick.copyCode() } }
    func copyUsername() { if let item = quick.selected, !item.username.isEmpty { put(item.username, item) } }
    func openSite() {
        guard let item = quick.selected, let link = site, !quick.asking.waiting else { return }
        quick.use(item)
        close()
        NSWorkspace.shared.open(link)
    }

    var mainPart: SecretPart? { quick.selected.flatMap { $0.damaged ? nil : $0.kind == .note && $0.hasNotes ? .notes : $0.hasSecret ? .secret : nil } }
    /// One that is not encrypted needs a question first, and only the window asks that.
    var site: URL? { quick.selected?.sites.first.flatMap { $0.isEncrypted ? $0.link : nil } }

    private func copy(_ part: SecretPart) { finish { await quick.copy(part) } }
    private func finish(_ work: @escaping @MainActor () async -> Bool) {
        guard !quick.asking.waiting else { return }
        Task { if await work() { close() } else { front() } }
    }
    private func put(_ text: String, _ item: Item) {
        guard !quick.asking.waiting else { return }
        Clip.put(text)
        quick.use(item)
        close()
    }
}

struct QuickSearch: View {
    @Environment(\.zoom) private var zoom
    let model: AppModel
    let acts: QuickActs
    var reach: @MainActor () async -> Void = {}
    /// Until then nothing is known about the vault.
    @State private var reached = false

    var body: some View {
        Group {
            switch model.phase {
            case .open: QuickList(quick: model.quick, acts: acts)
            case .locked where model.refused == nil && model.job == nil: LockView(model: model, openGluon: acts.openGluon).id(model.locks)
            case .starting where !reached: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel(L("Getting ready"))
            default: Nothing("lock", L("Please go on in the window of Gluon"), L("The vault cannot be opened here now")) { MainButton(L("Open Gluon")) { acts.openGluon() } }
            }
        }
        .frame(width: 560 * zoom, height: 400 * zoom).background(Color.page).styled(.body).tint(.fill)
        .onExitCommand { acts.close() }
        .task {
            await reach()
            reached = true
        }
        .onChange(of: model.phase) {
            guard model.phase == .open else { return }
            model.quick.begin()
            acts.front()
        }
        .task(id: model.phase) { if model.phase == .open { await model.quick.lookForPage() } }
    }
}

private struct QuickList: View {
    @Environment(\.zoom) private var zoom
    @Bindable var quick: Quick
    let acts: QuickActs

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 17 * zoom)).foregroundStyle(Color.soft).accessibilityHidden(true)
                SearchField(text: $quick.search, size: 18 * zoom, calls: 0, move: moved, submit: { acts.doMain() }, cancel: cancel)
            }
            .padding(.horizontal, 18).frame(height: 54 * zoom)
            Hairline()
            if let page = quick.page {
                Label(page.isFitted ? L("Fill in the page \(page.site) in Chrome") : L("Nothing here fits the page \(page.site) in Chrome, but you can copy"), systemImage: "globe")
                    .styled(.callout).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, minHeight: 30 * zoom, alignment: .leading).padding(.horizontal, 18)
                Hairline()
            }
            if quick.found.isEmpty {
                Nothing(nil, quick.search.isEmpty ? L("There is nothing here yet") : L("“\(quick.search.visible.short(20))” was not found"), quick.search.isEmpty ? L("Items that you add appear here") : L("Searched in names, user names, sites and kinds"))
            } else { list }
            Hairline()
            footer
        }
        .task(id: quick.search) {
            guard !quick.search.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { announce(quick.selected.map { L("\(quick.found.count) items. \($0.spoken)") } ?? L("Not found")) }
        }
    }

    private var list: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(quick.found) { item in
                        ItemRow(item: item, on: item.id == quick.selection)
                            // The first click chooses, as in the window, and the second one copies.
                            .onTapGesture { if quick.selection == item.id { acts.doMain() } else { quick.selection = item.id } }
                            .accessibilityAction { quick.selection = item.id }
                    }
                }
                .padding(8)
            }
            .onChange(of: quick.selection) { if let id = quick.selection { reader.scrollTo(id) } }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var footer: some View {
        Group {
            if quick.asking.outcome != .none { OutcomeLine(outcome: quick.asking.outcome) { quick.asking.stop() } } else {
                HStack(spacing: 16) {
                    if let main { key("↩", main) { acts.doMain() } }
                    if let item = quick.selected, !item.damaged {
                        if let part = acts.mainPart, quick.fits || quick.main != .copy(part) { key("⇧⌘C", item.name(of: part)) { acts.copyMain() } }
                        if item.hasCode, quick.fits || quick.main != .copyCode { key("⌥⌘C", L("Code")) { acts.copyCode() } }
                        if !item.username.isEmpty { key("⇧⌘U", item.kind.usernameName) { acts.copyUsername() } }
                        if acts.site != nil { key("⌘O", L("Open Site")) { acts.openSite() } }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 40 * zoom, alignment: .leading).padding(.horizontal, 18)
    }
    private var main: String? {
        if quick.fits { return L("Fill In") }
        return switch quick.main {
        case .copy(let part): quick.selected.map { L("Copy \($0.name(of: part))") }
        case .copyCode: L("Copy Code")
        case .copyPublicKey: L("Copy Public Key")
        case .show, nil: nil
        }
    }
    private func key(_ keys: String, _ name: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 5) {
                Text(keys).foregroundStyle(Color.soft).accessibilityHidden(true)
                Text(name)
            }
            .styled(.callout).lineLimit(1).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func moved(_ step: Int) {
        quick.move(by: step)
        if let item = quick.selected { announce(item.spoken) }
    }
    private func cancel() { if quick.asking.waiting { quick.asking.stop() } else if quick.search.isEmpty { acts.close() } else { quick.search = "" } }
}

private extension View {
    /// The owner's text size, which a window outside of the app's scenes does not have.
    func scaled() -> some View { modifier(Scaled()) }
}
private struct Scaled: ViewModifier {
    @AppStorage("textSize") private var size = TextSize.normal
    func body(content: Content) -> some View { content.environment(\.zoom, size.zoom) }
}
