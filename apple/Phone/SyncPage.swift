import AVFoundation
import GluonCore
import SwiftUI
import VisionKit

/// Joins this phone to the owner's Mac, and shows how it stands.
struct SyncPage: View {
    let model: VaultModel
    let sync: PhoneSync
    /// Without the Mac.
    @State var byKey = false
    /// Only for pictures of it.
    var still = false
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var typed = ""
    @State private var stopping = false
    @State private var joined = false

    var body: some View {
        NavigationStack {
            Form {
                content
                if let p = sync.problem ?? model.problem { Section { Problem(text: p) } }
                Section {} footer: { Text("Syncing is a trial. Until experts have checked the encryption, sync only passwords that you could replace, and keep them in 1Password too.") }
            }
            .navigationTitle("Sync with your Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(model.working) } }
        }
        .interactiveDismissDisabled(model.working || sync.digits != nil || sync.personDigits != nil)
        .confirmationDialog("Stop syncing on this iPhone?", isPresented: $stopping, titleVisibility: .visible) {
            Button("Stop syncing", role: .destructive) { Task { await sync.leave() } }
        } message: { Text("The items stay here, but no longer change with your Mac. Also remove this iPhone in Settings on your Mac.") }
        .task {
            while !still, !Task.isCancelled { // the time of the last exchange goes on by itself
                await sync.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onDisappear { sync.cancel() }
        // Otherwise nobody could open it.
        // What they came for is on the page behind.
        .onChange(of: sync.state?.situation) { if joined, sync.state?.situation == .on { dismiss() } }
        .onChange(of: model.step) { if model.step == .locked, !model.working { dismiss() } }
    }

    @ViewBuilder private var content: some View {
        if model.working || model.step == .looking { waiting("One moment…") } else if model.step == .open {
            switch sync.state?.situation {
            case nil: waiting("One moment…")
            // Joined with items of its own, the Mac would get some of them a second time.
            case .off: if let d = sync.digits { compare(d) } else if !model.items.isEmpty { first } else if sync.key != nil || byKey { keyed } else { scan { code in Task { await sync.join(code) } } }
            case .waiting:
                waiting("Waiting for your Mac")
                Section { Text("Confirm on your Mac that both show the same digits. Leave Gluon open on both.") }
                stop
            case .on: if let s = sync.state { status(s) }
            case .outdated:
                Section { Text("The keys of this vault were replaced, so it no longer belongs to your other devices. Stop syncing, then connect again.") }
                stop
            }
        } else { first }
    }
    /// The code comes first, then what the vault here needs.
    @ViewBuilder private var first: some View { if mayUseKey, sync.key != nil || byKey { keyed } else if sync.held == nil { scan(sync.hold) } else { start } }
    /// Items on this iPhone would be gone before it is known whether the password is right.
    private var mayUseKey: Bool { model.step == .empty || model.step == .open && model.items.isEmpty }

    @ViewBuilder private var start: some View {
        Section { SecretField(title: "Master password on your Mac", text: $password, inForm: true, submit: begin) } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if sync.hint != nil { Text("You have only one password to remember. Gluon compares it on this iPhone before it continues.") } else { Text("Use the same one here, so that you have only one to remember. Gluon can’t check that it’s the same, so look at it with the eye before you continue.") }
                Text("If you change it on your Mac later, it stays as it is here.")
                Text("You need it here once every 14 days. In between, Face ID or Touch ID opens the vault.")
                if model.step == .open { Text("What’s on this iPhone now is replaced by the items of your Mac.") }
            }
        }
        Section { Button("Continue", action: begin).frame(maxWidth: .infinity).disabled(password.isEmpty) }
    }
    private func begin() {
        let typed = password
        password = ""
        Task { await model.startEmpty(password: typed) }
    }

    @ViewBuilder private var keyed: some View {
        if sync.working { waiting("Connecting with your other devices") } else {
            Section {
                if sync.key != nil { Label("Secret Key", systemImage: "checkmark") } else {
                    TextField("Secret Key", text: $typed, prompt: Text(verbatim: "GSK0-…"), axis: .vertical).monospaced().textInputAutocapitalization(.characters).autocorrectionDisabled()
                }
                SecretField(title: "Master password on your Mac", text: $password, inForm: true, submit: enter)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("The Secret Key is on the PDF that you saved with Gluon on your Mac.")
                    Text("The password becomes that of this iPhone too. If you change it on your Mac later, it stays as it is here.")
                }
            }
            Section {
                Button("Continue", action: enter).frame(maxWidth: .infinity).disabled(password.isEmpty || sync.key == nil && typed.isEmpty)
                Button("Use another device or code") {
                    (byKey, typed) = (false, "")
                    sync.cancel()
                }.frame(maxWidth: .infinity)
            }
            if sync.key == nil { CameraSection(found: sync.hold) }
        }
    }
    private func enter() {
        let (code, secret) = (sync.key ?? typed, password)
        password = ""
        joined = true
        Task { await model.startByKey(code, password: secret) }
    }

    @ViewBuilder private func scan(_ found: @escaping @MainActor (String) -> Void) -> some View {
        if sync.working { waiting("Waiting for your Mac") } else {
            Section {
                Text("1. In Gluon’s settings on your Mac, open “Devices”")
                Text("2. Choose “Start Syncing” or, if you already have, “Add a Device…”")
                Text("3. Scan the QR code on your Mac")
            }
            CameraSection(found: found)
            if mayUseKey { Section { Button("Start with the Secret Key") { byKey = true } } footer: { Text("For when none of your devices is at hand. You can also scan the QR code of the Secret Key here.") } }
        }
    }

    @ViewBuilder private func compare(_ digits: String) -> some View {
        Section {
            Text("Does your Mac show the same digits?")
            Text(verbatim: "\(digits.prefix(3)) \(digits.dropFirst(3))").font(.system(.largeTitle, design: .monospaced).bold()).frame(maxWidth: .infinity).padding(.vertical, 8)
                .accessibilityLabel(digits.map { String($0) }.joined(separator: " "))
        } footer: { Text("If they’re different, somebody may be in between. Cancel, and start again.") }
        Section {
            Button("They’re the same") {
                joined = true
                Task { await sync.confirm() }
            }.frame(maxWidth: .infinity).disabled(sync.working)
            Button("Cancel", role: .cancel) { sync.cancel() }.frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func status(_ s: SyncState) -> some View {
        Section {
            LabeledContent("Last exchange") { if let last = s.last { Text(last, format: .dateTime.month().day().hour().minute()) } else { Text("Not yet") } }
            if let t = s.trouble { Problem(text: said(t)) }
            if s.isNearlyFull { Problem(text: String(localized: "The sync server is almost full. Once Gluon is up to date on all your devices, old changes there are cleared by themselves. If this stays, delete items you no longer need.")) }
            if let t = s.sharing { Problem(text: said(t)) }
            if s.left > 0 { Text("Some items were left out, because they’re damaged or made by a newer Gluon.") }
            if !s.conflicts.isEmpty { Text("Some items were changed on several devices. Choose on your Mac which version stays.") }
        } footer: { Text("Gluon syncs while this app is open and your vault is unlocked.") }
        Section("Devices") {
            ForEach(s.devices) { d in
                LabeledContent { if d.isThis { Text("This iPhone") } } label: {
                    Text(verbatim: d.number).monospaced()
                    if d.byKey { Text("Came in with the Secret Key") }
                }
            }
        }
        if let people = sync.sharing { PeopleSection(sync: sync, sharing: people) }
        stop
    }
    private var stop: some View {
        Section { Button("Stop syncing", role: .destructive) { stopping = true }.disabled(sync.working) }
    }
    private func waiting(_ what: LocalizedStringKey) -> some View {
        Section { HStack(spacing: 12) { ProgressView(); Text(what) } }
    }
}

/// Reads a code within a form.
struct CameraSection: View {
    let found: @MainActor (String) -> Void
    /// Another answer only in tests: a simulator has no camera.
    var supported = DataScannerViewController.isSupported
    var ask: @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .video) }
    /// Nil until the owner has answered. The scanner does not start by itself after that.
    @State private var camera: Bool?
    @State private var codes = 0
    @State private var failed = false

    var body: some View {
        // One row from the start. What is on a section without rows never runs, and the owner would not be asked.
        Section {
            VStack {
                if !supported { Text("This iPhone can’t scan codes") } else if camera == false {
                    Text("Allow the camera for this app in the iPhone’s Settings, then try again.")
                } else if failed {
                    Text("The camera didn’t start. Close other apps that use it, then try again.")
                    Button("Try again") { failed = false }.buttonStyle(.bordered)
                } else if camera == true {
                    // A new one for the next try, because each reads only once.
                    Scanner(found: { code in
                        codes += 1
                        found(code)
                    }, failed: { failed = true }).id(codes).frame(height: 320)
                } else { ProgressView().frame(height: 320) }
            }
            .frame(maxWidth: .infinity)
            .listRowInsets(camera == true && !failed ? EdgeInsets() : nil)
            .task { if supported { camera = await ask() } }
        }
    }
}
