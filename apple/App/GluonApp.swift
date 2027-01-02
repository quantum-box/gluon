import AppKit
import GluonCore
import SwiftUI

@main
struct GluonApp: App {
    @NSApplicationDelegateAdaptor private var ending: Ending
    @State private var model: AppModel
    @State private var setup: AgentSetup
    @State private var suggestions: Suggestions
    @State private var chrome = ChromePage(ChromeSetup(app: Bundle.main.bundleURL))
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    @State private var tab = SettingsTab.general
    private let runout = Runout(of: Bundle.main.bundleURL)
    static let worked = "agentWorked"
    @State private var updates: (any Updates)?

    init() {
        let agent = XPCTransport()
        let model = AppModel(agent, store: .standard)
        Ending.model = model
        model.passkeys = SystemPasskeys()
        model.wantsSettings = CommandLine.arguments.contains(settingsArgument)
        _model = State(initialValue: model)
        _suggestions = State(initialValue: Suggestions(model))
        let setup = AgentSetup(
            MacRegistration(), signed: AgentSetup.isSigned, placed: Bundle.main.bundlePath.hasPrefix("/Applications/"),
            worked: UserDefaults.standard.bool(forKey: Self.worked),
            greet: { try agent.greet() })
        _setup = State(initialValue: setup)
        // The window may not be there, so the search finds its way to the vault alone.
        let quick = QuickPanel(model, reach: {
            await setup.reach()
            await model.follow(setup)
        }, openGluon: {
            NSApplication.shared.activate()
            Ending.openWindow()
        })
        model.showQuick = { quick.toggle() }
        #if GLUON_RELEASE
        let updates = SparkleUpdates(model, setup)
        _updates = State(initialValue: updates)
        Ending.started = { updates?.start() }
        #endif
    }

    /// Started for the search alone, the window stays away until somebody opens it.
    private func launch(_ open: OpenWindowAction) -> SceneLaunchBehavior {
        Ending.openWindow = { open(id: "main") }
        return CommandLine.arguments.contains(quickArgument) ? .suppressed : .presented
    }

    var body: some Scene {
        Window("Gluon", id: "main") {
            Opening(tab: $tab) { RootView(model: model, setup: setup, runout: runout, openSettings: $0) }
                .guarded {
                    model.windowClosed()
                    if model.phase == .open { tellThatItStaysOpen(model) }
                }
                .sized(window: true)
                .task { suggestions.follow() }
                .task { await setup.reach() }
                .onChange(of: setup.worked) { UserDefaults.standard.set(setup.worked, forKey: Self.worked) }
        }
        .defaultSize(width: 960, height: 620)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(launch(openWindow))
        .restorationBehavior(.disabled) // nothing of a vault is kept by macOS for the next start
        .commands { VaultCommands(model: model, setup: setup, updates: updates) { tab = $0; openSettings() } }

        Settings { SettingsView(model: model, setup: setup, chrome: chrome, suggestions: suggestions, runout: runout, updates: updates, tab: $tab).guarded().sized() }
    }
}

/// Every way to quit passes here, also the menu bar's and logging out.
@MainActor private final class Ending: NSObject, NSApplicationDelegate {
    static weak var model: AppModel?
    static var started: () -> Void = {}
    static var openWindow: () -> Void = {}

    func applicationDidFinishLaunching(_ note: Notification) {
        Self.started()
        if CommandLine.arguments.contains(quickArgument) { Self.model?.showQuick() }
    }
    /// So that the search opens at once the next time.
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { Self.openWindow() }
        return true
    }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model, let lost = model.lostByQuitting else { return .terminateNow }
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (L("Quit now?"), lost)
        alert.addButton(withTitle: L("Continue"))
        alert.addButton(withTitle: L("Quit")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        model.quit()
        return .terminateNow
    }
}

/// Only a view can open the settings.
private struct Opening<Content: View>: View {
    @Environment(\.openSettings) private var open
    @Binding var tab: SettingsTab
    let content: (@escaping (SettingsTab) -> Void) -> Content
    init(tab: Binding<SettingsTab>, content: @escaping (@escaping (SettingsTab) -> Void) -> Content) { (_tab, self.content) = (tab, content) }
    var body: some View {
        content {
            tab = $0
            open()
        }
    }
}

private extension View {
    func sized(window: Bool = false) -> some View { modifier(Sized(window: window)) }
}
private struct Sized: ViewModifier {
    @AppStorage("textSize") private var size = TextSize.normal
    let window: Bool
    @ViewBuilder func body(content: Content) -> some View { if window { content.roomFor(size) } else { content.environment(\.zoom, size.zoom) } }
}

/// Only once: whoever closes the window may think that this also locks.
@MainActor private func tellThatItStaysOpen(_ model: AppModel) {
    let key = "toldThatClosingDoesNotLock"
    guard !UserDefaults.standard.bool(forKey: key) else { return }
    // The window is still closing.
    DispatchQueue.main.async {
        guard model.phase == .open else { return }
        UserDefaults.standard.set(true, forKey: key)
        let alert = NSAlert()
        alert.messageText = L("The vault stays open when you close the window. Press ⌘L to lock it")
        alert.addButton(withTitle: L("OK"))
        alert.addButton(withTitle: L("Lock"))
        if alert.runModal() == .alertSecondButtonReturn { model.lock() }
    }
}
