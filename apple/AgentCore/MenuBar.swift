import AppKit
import GluonCore

/// The app with the window. The agent goes on without it.
@MainActor package protocol WindowApp {
    var running: Bool { get }
    /// Also brings it to the front.
    func open(settings: Bool)
    /// Starts it for the search alone, and leaves the owner's app in front.
    func openQuick()
    func quit()
}

/// The only sign that the vault is open once the window is gone, so it belongs to the agent. Tells the state
/// and never what is stored.
@MainActor package final class MenuBar: NSObject, NSMenuDelegate {
    private let agent: Agent
    private let window: any WindowApp
    private let runout: Runout?
    private let keys: (any KeyWatch)?
    private var item: NSStatusItem?
    let menu = NSMenu()

    package init(_ agent: Agent, _ window: any WindowApp, runout: Runout? = nil, keys: (any KeyWatch)? = nil) {
        (self.agent, self.window, self.runout, self.keys) = (agent, window, runout, keys)
        super.init()
        (menu.delegate, menu.autoenablesItems) = (self, false)
    }

    package func follow() {
        agent.changed = { [weak self] in self?.show() }
        agent.openSearch = { [weak self] in self?.search() }
        show()
    }

    private func show() {
        keys?.watch(agent.rules.quick) { [weak self] in self?.search() }
        guard agent.rules.menuBar else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            return item = nil
        }
        let shown = item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        (item, shown.menu) = (shown, menu)
        shown.button?.image = NSImage(systemSymbolName: agent.isOpen ? "lock.open" : "lock", accessibilityDescription: L("Gluon, \(state)"))
        shown.button?.toolTip = L("Gluon, \(state)")
    }

    private var state: String { agent.isOpen ? L("Unlocked") : L("Locked") }

    package func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func line(_ title: String, _ act: Selector? = nil, _ key: String = "") {
            let i = NSMenuItem(title: title, action: act, keyEquivalent: key)
            (i.target, i.isEnabled) = (self, act != nil)
            menu.addItem(i)
        }
        line(L("Trial version (only secrets you can replace)"))
        line(state)
        // Who only uses it in the browser or with git may not open the window for months.
        if let runout, runout.isNear() { line(runout.isOver() ? L("Gluon’s signature has expired…") : L("Gluon’s signature expires soon…"), #selector(settings)) }
        menu.addItem(.separator())
        line(L("Open Gluon"), #selector(open))
        line(agent.rules.quick == .off ? L("Search…") : L("Search… (\(agent.rules.quick.keys))"), #selector(search))
        if agent.isOpen { line(L("Lock Now"), #selector(lock), "l") }
        menu.addItem(.separator())
        line(L("Settings…"), #selector(settings), ",")
        // Without the window there is nothing to quit: the agent stays.
        guard window.running else { return }
        menu.addItem(.separator())
        line(agent.isOpen ? L("Quit Gluon (Does Not Lock)") : L("Quit Gluon"), #selector(quit), "q")
        if agent.isOpen { line(L("Lock and Quit"), #selector(lockAndQuit)) }
    }

    @objc private func open() { window.open(settings: false) }
    @objc private func search() { if window.running { agent.showQuick() } else { window.openQuick() } }
    @objc private func lock() { agent.lock() }
    @objc private func settings() {
        let there = window.running
        window.open(settings: !there)
        if there { agent.showSettings() }
    }
    @objc private func quit() { window.quit() }
    @objc private func lockAndQuit() {
        agent.lock(waiting: true)
        window.quit()
    }
}

/// The app that this agent was shipped in, and no other one of the same name.
package struct OurWindow: WindowApp {
    /// Gluon.app/Contents/Helpers/GluonAgent.app
    package let place = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    package init() {}

    private var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Program.app.id).first { $0.bundleURL?.standardizedFileURL == place.standardizedFileURL }
    }
    package var running: Bool { app != nil }
    package func open(settings: Bool) {
        let how = NSWorkspace.OpenConfiguration()
        if settings { how.arguments = [settingsArgument] }
        NSWorkspace.shared.openApplication(at: place, configuration: how)
    }
    package func openQuick() {
        let how = NSWorkspace.OpenConfiguration()
        (how.arguments, how.activates) = ([quickArgument], false)
        NSWorkspace.shared.openApplication(at: place, configuration: how)
    }
    package func quit() { app?.terminate() }
}
