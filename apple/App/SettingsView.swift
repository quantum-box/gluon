import AuthenticationServices
import GluonCore
import SafariServices
import SwiftUI

enum SettingsTab { case general, lock, phone, devices, backups, activity, browsers }

struct SettingsView: View {
    let model: AppModel
    let setup: AgentSetup
    let chrome: ChromePage
    let suggestions: Suggestions
    var runout: Runout?
    var updates: (any Updates)?
    @Binding var tab: SettingsTab

    var body: some View {
        TabView(selection: $tab) {
            SettingsPage { GeneralSettings(model: model, setup: setup, runout: runout, updates: updates) }.tabItem { Label(L("General"), systemImage: "gearshape") }.tag(SettingsTab.general)
            // Nothing is shown that does not work now.
            if model.rules != nil, setup.step == .ready { SettingsPage { LockSettings(model: model) }.tabItem { Label(L("Locking"), systemImage: "lock") }.tag(SettingsTab.lock) }
            if setup.step == .ready { SettingsPage(height: 420) { PhoneSettings(model: model) }.tabItem { Label(L("Phone"), systemImage: "iphone") }.tag(SettingsTab.phone) }
            // Only in a build for trying it out.
            if setup.step == .ready, model.sync?.possible == true || tab == .devices { SettingsPage(height: 520) { SyncSettings(model: model) }.tabItem { Label(L("Devices"), systemImage: "laptopcomputer.and.iphone") }.tag(SettingsTab.devices) }
            SettingsPage(height: 460) { BackupSettings(model: model, ready: setup.step == .ready) }.tabItem { Label(L("Backups"), systemImage: "externaldrive") }.tag(SettingsTab.backups)
            // The menu leads here at any time, so it says why there is nothing.
            SettingsPage(height: 480) { ActivitySettings(model: model, ready: setup.step == .ready) }.tabItem { Label(L("Activity"), systemImage: "clock.arrow.circlepath") }.tag(SettingsTab.activity)
            SettingsPage(height: 600) { BrowserSettings(chrome: chrome, suggestions: suggestions, placed: setup.step != .misplaced) }.tabItem { Label(L("Browsers"), systemImage: "globe") }.tag(SettingsTab.browsers)
        }
        .task { await model.refreshRules() }
    }
}

struct SettingsPage<Content: View>: View {
    @Environment(\.zoom) private var zoom
    var height: CGFloat = 380
    @ViewBuilder var content: Content
    /// With room for the title and the tabs. The page scrolls.
    static func height(_ wanted: CGFloat, on screen: CGFloat?) -> CGFloat { min(wanted, max((screen ?? .infinity) - 110, 300)) }
    var body: some View {
        Form { content }.formStyle(.grouped)
            .styled(.body).buttonStyle(FittedButton()).frame(width: 560 * zoom, height: Self.height(height * zoom, on: NSScreen.main?.visibleFrame.height))
    }
}

struct GeneralSettings: View {
    let model: AppModel
    let setup: AgentSetup
    let runout: Runout?
    let updates: (any Updates)?
    @AppStorage("textSize") private var size = TextSize.normal
    @State private var asking: Asking

    init(model: AppModel, setup: AgentSetup, runout: Runout? = nil, updates: (any Updates)? = nil) {
        (self.model, self.setup, self.runout, self.updates) = (model, setup, runout, updates)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Section {
            LabeledContent(L("Text size")) { Segments(name: L("Text size"), all: TextSize.allCases.map { ($0, $0.name) }, value: $size) }
            if setup.step == .ready {
                if let rules = model.rules {
                    Toggle(L("Show in the menu bar"), isOn: rule(\.menuBar, rules, model, asking)).disabled(asking.waiting)
                    Picker(selection: rule(\.quick, rules, model, asking)) { ForEach(QuickKey.allCases, id: \.self) { Text($0 == .off ? L("Off") : $0.keys) } } label: {
                        Text(L("Search from any app"))
                        Text(L("Finds an item and copies from it, without leaving the app that you are in.")).help()
                    }
                    .disabled(asking.waiting)
                }
                LabeledContent(L("Gluon’s background helper")) {
                    HStack {
                        Text(L("Running")).foregroundStyle(Color.soft)
                        Button(L("Open Login Items")) { setup.openSettings() }
                    }
                }
            }
        } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        if setup.step == .ready { Section { Toggle(isOn: Bindable(model).findsLeaks) {
            Text(L("Look for leaked passwords"))
            Text(L("Once a day, Gluon asks the service Have I Been Pwned on the internet whether your passwords are in known leaks. Only the first five digits of a password’s fingerprint leave this Mac, and about a thousand leaked passwords share them. No password, site or user name is sent.")).help()
        } } }
        SpaceSettings(model: model)
        if let updates { UpdateSettings(updates: updates) }
        if let runout { Section { life(runout) } }
    }

    private func life(_ r: Runout) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(L("This Gluon’s signature expires on")) { Text(StoppedPage.day(r.day)).foregroundStyle(r.isNear() ? Color.warn : .soft) }
            if r.isNear() { Label(r.warning, systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
            Text(Edition.needsDeveloperID ? L("After that day Gluon can no longer be opened. Before then, install a newer version. Your vault stays as it is.") : L("After that day Gluon can no longer be opened. Before then, install it again with apple/install.sh from the source. Your vault stays as it is.")).help()
        }
    }
}

extension Runout {
    @MainActor var warning: String {
        isOver() ? L("The signature has expired. If you quit, you cannot open Gluon again. Please install it again") : L("The signature expires on \(StoppedPage.day(day)), and then Gluon can no longer be opened. Please install it again before that")
    }
}

struct LockSettings: View {
    let model: AppModel
    @State private var asking: Asking

    init(model: AppModel) {
        self.model = model
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        if let rules = model.rules {
            Section {
                Picker(L("When not in use"), selection: rule(\.idleMinutes, rules, model, asking)) { ForEach(1...Rules.longest, id: \.self) { Text(L("Lock after \($0) minutes")) } }
                if model.canUseTouch { Toggle(L("Open with Touch ID"), isOn: rule(\.touch, rules, model, asking)) }
                Toggle(isOn: rule(\.asks, rules, model, asking)) {
                    Text(L("Ask each time before showing or copying"))
                    Text(L("When this is off, Gluon’s window and its small search show and copy without asking while the vault is open. Changes, AutoFill and the terminal still ask.")).help()
                }
                .disabled(asking.waiting)
            } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
            if model.passkeys != nil, model.ownPasskey.domain != nil { PasskeySettings(model: model) }
            Section {
                Text(model.ownPasskey.asks != nil ? L("Gluon also always locks when your Mac sleeps, when the screen is locked, and 8 hours after you opened it. After your Mac restarts, you need your passkey or your master password.")
                    : L("Gluon also always locks when your Mac sleeps, when the screen is locked, and 8 hours after you opened it. After your Mac restarts, you always need your master password.")).help()
            }
        }
    }
}

struct BackupSettings: View {
    let model: AppModel
    var ready = true
    @State private var asking: Asking
    @State private var chooser = Chooser()

    init(model: AppModel, ready: Bool = true) {
        (self.model, self.ready) = (model, ready)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Group {
            if ready, let b = model.backups {
                Section {
                    LabeledContent(L("Last backup")) { Text(last(b)).foregroundStyle(Color.soft) }
                    if let p = b.problem {
                        LabeledContent {
                            Button(L("Try Again")) { use(b.isUsual ? nil : URL(filePath: b.folder), L("Gluon will try again")) }.disabled(asking.waiting)
                        } label: { Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
                    }
                    folder(b)
                } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
                if !b.old.isEmpty { Section { left(b.old) } }
                Section { explanation }
            } else { Section { Text(ready ? L("Not known yet.") : L("Gluon’s background helper is not running, so none can be made.")).foregroundStyle(Color.soft) } }
        }
        .task { await model.refreshBackups() }
        .onDisappear { chooser.close() }
    }

    private func folder(_ b: Backups) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Where they are saved"))
            Stored(b.folder.visible).foregroundStyle(Color.soft)
            HStack {
                Button(L("Change…")) { choose() }.disabled(asking.waiting || chooser.isOpen)
                if !b.isUsual { Button(L("Use the Usual Place")) { use(nil) }.disabled(asking.waiting) }
                Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: b.folder)]) }.disabled(b.last == nil)
            }
            Text(b.isUsual ? L("This is on this Mac, so the backups are lost together with it if it breaks. Choose a folder on an external disk, or also put one on another disk with “Make a Backup…”.") : L("The backups in the earlier place stay until you replace the keys.")).help()
        }
    }

    private func left(_ folders: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("There may still be backups that open with an old password"), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            ForEach(folders, id: \.self) { Stored($0.visible).foregroundStyle(Color.soft) }
            Text(L("They are deleted after the next backup has been checked, while the vault is open with your new password. If they are on an external disk, connect it, lock the vault, and open it again. If they do not go away, delete the old files whose names start with “Gluon-auto-” in Finder.")).help()
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("While the vault is open, a backup is made automatically if something has changed, at most once an hour. One for each day is kept, for the latest \(Backups.days) days. Each one is read back and checked.")).help()
            Text(L("Backups stay encrypted. To open one, you need the master password or the recovery code from that time. Items that you deleted are still in earlier backups.")).help()
            Text(L("When you replace your password and keys: the earlier backups stay until you have opened the vault with your new password and a new backup has been checked. Then the automatic backups that open with the old password are deleted. Those on a disk that is not connected are deleted when the next one is made after you connect it. Backups that you made yourself or copied elsewhere are not deleted.")).help()
        }
    }

    private func last(_ b: Backups) -> String {
        guard let day = b.last else { return L("None yet. If there are items, one is made while the vault is open") }
        let time = day.formatted(.verbatim("\(hour: .defaultDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
        return L("\(StoppedPage.day(day)) \(time), \(b.items) items")
    }

    private func choose() {
        Task {
            let panel = NSOpenPanel()
            (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories, panel.prompt) = (false, true, true, L("Save Here"))
            if let f = await chooser.ask(panel) { use(f) }
        }
    }
    private func use(_ f: URL?, _ done: String = L("From the next backup on, they are saved here")) {
        Task {
            await asking(refused: L("Nothing was changed")) {
                try await model.setBackupFolder(f)
                return done
            }
        }
    }
}

/// Shows what the agent does, not what was clicked, until it has said yes.
@MainActor private func rule<T>(_ path: WritableKeyPath<Rules, T>, _ rules: Rules, _ model: AppModel, _ asking: Asking) -> Binding<T> {
    Binding { rules[keyPath: path] } set: {
        var new = rules
        new[keyPath: path] = $0
        Task {
            await asking(refused: L("Canceled. Nothing was changed")) {
                try await model.setRules(new)
                return nil
            }
        }
    }
}

/// What Safari says of our extension. The tests never ask the real one.
@MainActor enum SafariExtension {
    static var look: (@escaping @MainActor (Bool?) -> Void) -> Void = { tell in
        SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: Program.safari.id) { state, _ in
            let on = state?.isEnabled
            Task { @MainActor in tell(on) }
        }
    }
}

struct BrowserSettings: View {
    let chrome: ChromePage
    let suggestions: Suggestions
    /// Chrome keeps the full path of the app.
    let placed: Bool
    @State private var problem: String?
    @State private var copied = false
    /// Nil if Safari does not know our extension, for example after it was only just installed.
    @State private var saving: Bool?
    @State private var savingProblem: String?

    var body: some View {
        Section("Safari") {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("In “AutoFill & Passwords” of macOS, turn on \(nameInSettings). Then you can choose Gluon when you click a login field. This setting is also for passkeys, both in Safari and in Chrome (it has not been tried with Chrome yet).")).fixedSize(horizontal: false, vertical: true)
                Button(L("Open macOS Settings")) { ASSettingsHelper.openCredentialProviderAppSettings { e in if e != nil { Task { @MainActor in problem = L("It could not be opened. Please go to System Settings → General → AutoFill & Passwords") } } } }
                if let problem { Text(problem).styled(.callout).foregroundStyle(Color.bad) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle(L("Suggest user names from Gluon below login fields"), isOn: Binding { suggestions.on } set: { suggestions.set($0) })
                Text(L("While this is on, macOS remembers the addresses of the sites, the user names, and a number for each item (for passkeys, their number too) outside the vault. They stay there when Gluon is locked. Passwords, codes and the names of items are not given to macOS. When you turn this off, everything that was given is deleted.")).help()
                if let n = suggestions.note { Text(n).styled(.callout).fixedSize(horizontal: false, vertical: true) }
                if let p = suggestions.problem { Text(p).styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true) }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(L("To fill in cards and addresses in Safari, to save the passwords that you type, and to make strong ones, also turn on the extension \(nameInSettings) in Safari’s settings. Safari asks on which sites it may work. Passwords and codes it does not fill in: macOS does that, with the setting above.")).fixedSize(horizontal: false, vertical: true)
                Button(L("Open Safari’s Settings")) { SFSafariApplication.showPreferencesForExtension(withIdentifier: Program.safari.id) { e in
                    let failed = e != nil
                    Task { @MainActor in savingProblem = failed ? L("It could not be opened. Please go to Safari → Settings → Extensions") : nil }
                } }
                if let savingProblem { Text(savingProblem).styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true) }
            }
            if let saving {
                LabeledContent(L("Extension in Safari")) {
                    if saving { Label(L("Turned on"), systemImage: "checkmark").foregroundStyle(Color.mark) } else { Text(L("Turned off")) }
                }
            }
        }
        Section("Chrome") {
            VStack(alignment: .leading, spacing: 10) {
                step(1, L("Paste the following into the address bar of Chrome and open it. Then turn on “Developer mode” at the top right. Leave it on, because turning it off also stops the extension.")) {
                    Text(verbatim: ChromePage.address).styled(.callout, mono: true).textSelection(.enabled)
                    Button(copied ? L("Copied") : L("Copy")) {
                        Clip.put(ChromePage.address)
                        copied = true
                    }.accessibilityLabel(L("Copy the address \(ChromePage.address)"))
                }
                step(2, L("From Finder, drag the folder of the extension, which is inside Gluon, onto that page in Chrome.")) {
                    Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([chrome.extensionFolder]) }.disabled(!placed)
                }
                step(3, L("Press “Register” below. Reload the pages that were already open in Chrome.")) { EmptyView() }
                Text(L("To search from Chrome, press the puzzle piece at the top right there and pin Gluon. Its button opens the search. Right-click it to hide Gluon’s buttons on the site you are on, or to show them again.")).help()
            }
            LabeledContent(L("State now")) {
                switch chrome.state {
                case .none: Text(L("Not registered"))
                case .ours: Label(L("Registered"), systemImage: "checkmark").foregroundStyle(Color.mark)
                case .other: Label(L("A Gluon in another place is registered"), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(chrome.state == .other ? L("“Register” replaces the contents of this file with the following.") : L("“Register” writes only the following one file.")).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: chrome.file).styled(.callout, mono: true).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(L("See What Is Written")) {
                    Text(verbatim: chrome.contents).styled(.callout, mono: true).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
                if !placed { Text(L("Please move Gluon to the “Applications” folder first.")).styled(.callout).foregroundStyle(Color.warn) }
                if let p = chrome.problem { Text(p).styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Button(L("Register")) { chrome.install() }.disabled(chrome.state == .ours || !placed)
                    Button(L("Remove Registration")) { chrome.remove() }.disabled(chrome.state == .none)
                }
                Text(L("“Remove Registration” deletes only this file. Please remove the extension on Chrome’s own page.")).help()
                Text(L("After you update Gluon, press the reload button of Gluon (the round arrow) on Chrome’s extensions page, and reload the pages that were already open. Until you do, filling in may not work in Chrome.")).help()
                Text(L("If you once loaded the extension from the source folder, reloading keeps using the old one in that folder. Do step 2 again to change to the one inside Gluon.")).help()
            }
        }
        .task { chrome.look() }
        // Also when the owner comes back from Safari's settings.
        .task { look() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in look() }
    }
    private func look() { SafariExtension.look { saving = $0 } }
    private func step(_ n: Int, _ text: String, @ViewBuilder _ act: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").foregroundStyle(Color.soft).monospacedDigit()
            VStack(alignment: .leading, spacing: 6) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) { act() }
            }
        }
    }
}
