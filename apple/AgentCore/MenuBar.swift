import AppKit
import GluonCore

/// The app with the window. The agent goes on without it.
@MainActor package protocol WindowApp {
    var running: Bool { get }
    /// Also brings it to the front.
    func open(settings: Bool)
    func quit()
}

/// The only sign that the vault is open once the window is gone, so it belongs to the agent. Tells the state
/// and never what is stored.
@MainActor package final class MenuBar: NSObject, NSMenuDelegate {
    private let agent: Agent
    private let window: any WindowApp
    private let runout: Runout?
    private var item: NSStatusItem?
    let menu = NSMenu()

    package init(_ agent: Agent, _ window: any WindowApp, runout: Runout? = nil) {
        (self.agent, self.window, self.runout) = (agent, window, runout)
        super.init()
        (menu.delegate, menu.autoenablesItems) = (self, false)
    }

    package func follow() {
        agent.changed = { [weak self] in self?.show() }
        show()
    }

    private func show() {
        guard agent.rules.menuBar else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            return item = nil
        }
        let shown = item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        (item, shown.menu) = (shown, menu)
        shown.button?.image = NSImage(systemSymbolName: agent.isOpen ? "lock.open" : "lock", accessibilityDescription: "Gluon、\(state)")
        shown.button?.toolTip = "Gluon、\(state)"
    }

    private var state: String { agent.isOpen ? "開いています" : "ロック中" }

    package func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func line(_ title: String, _ act: Selector? = nil, _ key: String = "") {
            let i = NSMenuItem(title: title, action: act, keyEquivalent: key)
            (i.target, i.isEnabled) = (self, act != nil)
            menu.addItem(i)
        }
        line("試用版（替えのきく秘密だけ）")
        line(state)
        // Who only uses it in the browser or with git may not open the window for months.
        if let runout, runout.isNear() { line("Gluonの署名の期限が\(runout.isOver() ? "切れました" : "近づいています")…", #selector(settings)) }
        menu.addItem(.separator())
        line("Gluonを開く", #selector(open))
        if agent.isOpen { line("今すぐロック", #selector(lock), "l") }
        menu.addItem(.separator())
        line("設定…", #selector(settings), ",")
        // Without the window there is nothing to quit: the agent stays.
        guard window.running else { return }
        menu.addItem(.separator())
        line(agent.isOpen ? "Gluonを終了（ロックしません）" : "Gluonを終了", #selector(quit), "q")
        if agent.isOpen { line("ロックして終了", #selector(lockAndQuit)) }
    }

    @objc private func open() { window.open(settings: false) }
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
        NSRunningApplication.runningApplications(withBundleIdentifier: Program.app.rawValue).first { $0.bundleURL?.standardizedFileURL == place.standardizedFileURL }
    }
    package var running: Bool { app != nil }
    package func open(settings: Bool) {
        let how = NSWorkspace.OpenConfiguration()
        if settings { how.arguments = [settingsArgument] }
        NSWorkspace.shared.openApplication(at: place, configuration: how)
    }
    package func quit() { app?.terminate() }
}
