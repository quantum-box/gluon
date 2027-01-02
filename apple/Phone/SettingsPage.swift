import AuthenticationServices
import GluonCore
import SwiftUI

/// Everything about the app itself, and not about one item.
struct SettingsPage: View {
    @Bindable var model: VaultModel
    /// To the items, where a backup that was chosen is opened.
    let toItems: () -> Void
    @State private var connecting = false
    @State private var listing = false
    @State private var allowing = false
    @State private var choosing = false
    @State private var removing = false
    /// Whether iOS lets Gluon fill in. Nil until it has said so.
    @State private var fillsIn: Bool?
    @Environment(\.scenePhase) private var phase

    private var hasVault: Bool { [.open, .locked].contains(model.step) }

    var body: some View {
        NavigationStack {
            Form {
                if model.sync != nil {
                    Section {
                        Button { connecting = true } label: {
                            LabeledContent { if model.step == .open { model.sync?.isOn == true ? Text("On") : Text("Off") } } label: { Label("Sync with your Mac", systemImage: "arrow.triangle.2.circlepath") }
                        }
                        .disabled(model.step != .open)
                    } footer: { if model.step == .locked { Text("Unlock Gluon to change this.") } }
                }
                filling
                safety
                if model.step == .open { Section { Button("Passwords that were made", systemImage: "wand.and.sparkles") { listing = true } } }
                if hasVault {
                    Section("This iPhone") {
                        // It would replace what is kept in step with the Mac.
                        if model.sync?.isOn != true { Button("Update from a Mac backup", systemImage: "arrow.down.doc") { choosing = true } }
                        Button("Remove from this iPhone", systemImage: "trash", role: .destructive) { removing = true }
                    }
                }
                Section { LabeledContent("Version") { Text(verbatim: Self.version) } } footer: { TrialNote().padding(.top, 8) }
            }
            .navigationTitle("Settings")
        }
        .task(id: phase) { if phase == .active { fillsIn = await PhoneNames().isEnabled() } }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [VaultModel.backupType]) {
            if case .success(let file) = $0 {
                toItems()
                model.choose(file)
            }
        }
        .sheet(isPresented: $connecting) { if let s = model.sync { SyncPage(model: model, sync: s) } }
        .sheet(isPresented: Binding { listing && model.step == .open } set: { listing = $0 }) { MadePage(model: model).tint(Color.mark) }
        .alert("Look for leaked passwords?", isPresented: $allowing) {
            Button("Turn on") { model.findsLeaks = true }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Once a day, Gluon asks the service Have I Been Pwned on the internet whether your passwords are in known leaks. Only the first five digits of a password’s fingerprint leave this iPhone, and about a thousand leaked passwords share them. No password, site or user name is sent.") }
        .confirmationDialog("Remove the vault from this iPhone?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await model.remove() } }
        } message: { Text("Only the copy on this iPhone is deleted. The vault on your Mac stays as it is.") }
    }

    private var filling: some View {
        Section {
            if fillsIn == true { Label("AutoFill is on", systemImage: "checkmark.circle") } else {
                Button("Turn on AutoFill", systemImage: "text.cursor") { Task { await turnOn() } }
            }
            Toggle("Suggest user names above the keyboard", systemImage: "keyboard", isOn: $model.suggestsNames)
        } header: { Text("AutoFill") } footer: {
            Text("For the suggestions, iOS keeps the sites and user names of your items, also while Gluon is locked. It gets no password and no item name.")
        }
    }
    private func turnOn() async {
        let asked = Date()
        var on = await ASSettingsHelper.requestToTurnOnCredentialProviderExtension()
        // iOS asks only now and then. If it did not, the owner does it in its settings.
        if !on, Date().timeIntervalSince(asked) < 1 { try? await ASSettingsHelper.openCredentialProviderAppSettings() }
        if !on { on = await PhoneNames().isEnabled() }
        fillsIn = on
        model.renewNames()
    }

    private var safety: some View {
        Section {
            Picker(selection: $model.idleMinutes) { ForEach(VaultModel.idleChoices, id: \.self) { Text("After \(String($0)) min").tag($0) } } label: { Label("Lock when not used", systemImage: "lock") }
            Picker(selection: $model.clearsAfter) { ForEach(VaultModel.clearChoices, id: \.self) { Text("After \(String($0)) seconds").tag($0) } } label: { Label("Clear what was copied", systemImage: "doc.on.clipboard") }
            Toggle("Look for leaked passwords", systemImage: "exclamationmark.shield", isOn: Binding { model.findsLeaks } set: { if $0 { allowing = true } else { model.findsLeaks = false } })
            if model.step == .open { Button("Lock now", systemImage: "lock.fill") { Task { await model.lockHere() } } }
        } header: { Text("Security") } footer: { Text("Gluon also locks at once when you leave the app.") }
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? ""
    }
}
