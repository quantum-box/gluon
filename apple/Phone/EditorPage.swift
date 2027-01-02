import GluonCore
import SwiftUI
import UIKit

/// Adds an item, or changes one. Shows no saved secret: what is not touched stays as it is.
struct EditorPage: View {
    let model: VaultModel
    @Bindable var editing: Editing
    @State private var discarding = false
    @State private var scanning = false
    @State private var length = 20.0
    @State private var symbols = true
    @State private var words = false
    @Environment(\.scenePhase) private var phase

    private var item: Item? { editing.item }
    private var draft: Draft { editing.draft }

    var body: some View {
        NavigationStack {
            Form {
                if editing.conflict {
                    Section { Problem(text: String(localized: "Not saved. This item was changed somewhere else first. What you typed is still here, but it’s lost when you choose “Cancel”. Write down what you need, then open the item again.")) }
                }
                if let p = editing.problem { Section { Problem(text: p) } }
                if let stops = item?.stopsByEditing { Section { Problem(text: stops) } }
                Group {
                    names
                    secret
                    code
                    sites
                    passkeys
                    fields
                    notes
                    more
                }
                .disabled(editing.saving)
                Section {} footer: { TrialNote() }
            }
            .navigationTitle(item == nil ? "New item" : "Edit item").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if editing.changed { discarding = true } else { model.dropEditing() } }.disabled(editing.saving)
                        .confirmationDialog("Discard what you typed?", isPresented: $discarding, titleVisibility: .visible) {
                            Button("Discard", role: .destructive) { model.dropEditing() }
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editing.saving { ProgressView() } else { Button("Save") { Task { await model.save() } }.disabled(!draft.isComplete || editing.conflict || !model.canEdit) }
                }
            }
            .navigationDestination(isPresented: $scanning) {
                CodePage { found in
                    editing.draft.oneTimeCode = found
                    scanning = false
                }
            }
        }
        .interactiveDismissDisabled()
        // A sheet lies above what covers the rest of the app.
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
        .onChange(of: editing.draft) { model.touched() }
        .onChange(of: draft.addresses.first?.site.url) { editing.nameAfterSite() }
    }

    @ViewBuilder private var names: some View {
        Section {
            if item == nil {
                Picker("Kind", selection: $editing.draft.kind) { ForEach([Kind.login, .card, .address, .token, .note], id: \.self) { Text(verbatim: $0.name).tag($0) } }
            }
            LabeledContent("Name") { TextField("Name", text: $editing.draft.title) }
            if [.card, .address].contains(draft.kind) {
                LabeledContent { TextField(text: $editing.draft.username) { Text(verbatim: draft.kind.usernameName) }.autocorrectionDisabled() } label: { Text(verbatim: draft.kind.usernameName) }
            } else if draft.kind.hasNameOfItsOwn || !draft.username.isEmpty || item?.username.isEmpty == false {
                LabeledContent("User name") { TextField("User name", text: $editing.draft.username).exact(.emailAddress) }
            }
        } footer: { if draft.lacksUsername { Text("The user name is empty. Only the password will be filled in.") } }
    }

    @ViewBuilder private var secret: some View {
        if draft.kind.isForSecret || !draft.secret.isEmpty || item?.hasSecret == true {
            Section(draft.kind.secretName) {
                if item?.hasSecret == true, !editing.opened.contains(.secret) || draft.removesSecret {
                    kept(removed: draft.removesSecret) { editing.opened.insert(.secret) } remove: { (editing.draft.removesSecret, editing.draft.secret) = (true, "") } back: { editing.draft.removesSecret = false }
                } else if draft.kind == .sshKey {
                    TextField("Paste the private key", text: $editing.draft.secret, axis: .vertical).exact(.asciiCapable).font(.footnote.monospaced()).lineLimit(3...8)
                } else {
                    SecretField(title: item != nil ? "New value" : draft.kind == .login ? "Password" : "Contents", text: $editing.draft.secret, inForm: true)
                    if draft.kind == .login { maker }
                }
            }
        }
    }
    /// Makes a password only when asked: the site may already know another one.
    @ViewBuilder private var maker: some View {
        if let made = editing.made, made == draft.secret {
            Text(verbatim: made).font(.body.monospaced()).textSelection(.enabled)
            Picker("Kind of password", selection: $words) {
                Text("Characters").tag(false)
                Text("Words").tag(true)
            }
            .pickerStyle(.segmented).onChange(of: words) { make() }
            if !words { HStack {
                Slider(value: $length, in: 12...40, step: 1) { Text("Length") }.onChange(of: length) { make() }
                Text("Length: \(length.formatted())").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Toggle("Use symbols", isOn: $symbols).onChange(of: symbols) { make() } }
            Text("You don’t need to remember it. Change the password at the site to this one too.").font(.footnote).foregroundStyle(.secondary)
        }
        Button("Make a strong password", systemImage: "wand.and.sparkles", action: make)
            // It may be copied from here and never saved. Not each one on the way to the right length.
            .task(id: editing.made) {
                guard let made = editing.made, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
                await model.keepMade(made, site: draft.addresses.first?.site.link?.host() ?? draft.title)
            }
    }
    private func make() {
        guard words else { return take(randomPassword(length: Int(length), symbols: symbols)) }
        Task { if let all = await model.words(), words { take(all.joined(separator: "-")) } }
    }
    private func take(_ new: String) { (editing.made, editing.draft.secret) = (new, new) }

    @ViewBuilder private var code: some View {
        if item?.hasCode == true, !editing.opened.contains(.code) || draft.removesCode {
            Section("One-time code") {
                kept(removed: draft.removesCode) { editing.opened.insert(.code) } remove: { (editing.draft.removesCode, editing.draft.oneTimeCode) = (true, "") } back: { editing.draft.removesCode = false }
            }
        } else if editing.opened.contains(.code) || !draft.oneTimeCode.isEmpty {
            Section("One-time code") {
                SecretField(title: "Setup key", text: $editing.draft.oneTimeCode, inForm: true)
                Button("Scan the site’s QR code", systemImage: "qrcode.viewfinder") { scanning = true }
            }
        }
    }

    @ViewBuilder private var sites: some View {
        if draft.kind == .login || !(item?.sites ?? []).isEmpty || draft.addresses.contains(where: { !$0.site.url.isEmpty }) {
            Section("Sites") {
                ForEach($editing.draft.addresses) { $a in
                    HStack {
                        TextField(text: $a.site.url, prompt: Text(verbatim: "example.com")) { Text("Site") }.exact(.URL)
                        minus("Delete site") { editing.draft.addresses.removeAll { $0.id == a.id } }
                    }
                    if draft.kind == .login { Toggle("Use AutoFill on the whole site", isOn: $a.site.wholeSite).font(.subheadline) }
                }
                Button("Add a site", systemImage: "plus") { editing.draft.addresses.append(.init()) }
            }
        }
    }

    @ViewBuilder private var passkeys: some View {
        if let item, !item.passkeys.isEmpty {
            Section("Passkeys") {
                ForEach(Array(item.passkeys.enumerated()), id: \.offset) { i, k in
                    let removed = draft.removedPasskeys.contains(i)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: k.spoken)
                        if removed { Text("If you have no other way to sign in, you will lose access to that account.").font(.footnote).foregroundStyle(.red) }
                    }
                    kept(removed: removed) { editing.draft.removedPasskeys.insert(i) } back: { editing.draft.removedPasskeys.remove(i) }
                }
            }
        }
    }

    @ViewBuilder private var fields: some View {
        let parts = draft.fields.filter { $0.part != nil }.count
        if parts > 0 {
            Section { ForEach($editing.draft.fields) { $f in if let part = f.part { known(part, $f) } } } header: { Text(verbatim: draft.kind.name) }
        }
        if draft.fields.count > parts {
            Section("More") {
                ForEach($editing.draft.fields) { $f in
                    if f.part == nil {
                        HStack {
                            TextField("Name of the field", text: $f.name)
                            minus("Delete field") { editing.draft.remove(f.id) }
                        }
                        SecretField(title: f.saved == nil ? "Contents" : "Not changed", text: $f.value, inForm: true)
                    }
                }
            }
        }
    }
    /// Its name is beside it, because it does not say anything else once something is typed.
    private func known(_ part: Kind.Part, _ f: Binding<Draft.Field>) -> some View {
        let kept = f.wrappedValue.saved != nil
        return LabeledContent {
            HStack {
                if part.hidden { SecretField(title: kept ? "Not changed" : "Contents", text: f.value, inForm: true) } else {
                    TextField(text: f.value, prompt: kept ? Text("Not changed") : part.name == "cc-exp" ? Text(verbatim: "MM/YY") : nil) { Text(verbatim: part.label) }
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(part.keyboard)
                }
                if kept { minus("Delete field") { editing.draft.remove(f.wrappedValue.id) } }
            }
        } label: { Text(verbatim: part.label) }
    }

    @ViewBuilder private var notes: some View {
        if item?.hasNotes == true, draft.notesAreHidden || draft.removesNotes {
            Section("Notes") {
                kept(removed: draft.removesNotes, change: showNotes) { editing.draft.removesNotes = true } back: { editing.draft.removesNotes = false }
            }
        } else if draft.kind == .note || item?.hasNotes == true || editing.opened.contains(.notes) || !draft.notes.isEmpty {
            Section("Notes") { TextField("Notes", text: $editing.draft.notes, axis: .vertical).lineLimit(3...12) }
        }
    }
    private func showNotes() {
        guard let item else { return }
        Task { if let text = await model.reveal(item, .notes) { editing.draft.show(notes: text) } }
    }

    private var more: some View {
        Section {
            if draft.kind == .login, item?.hasCode != true, !editing.opened.contains(.code) { Button("Add a one-time code", systemImage: "plus") { editing.opened.insert(.code) } }
            if draft.kind != .note, item?.hasNotes != true, !editing.opened.contains(.notes) { Button("Add notes", systemImage: "plus") { editing.opened.insert(.notes) } }
            Button("Add a field", systemImage: "plus") { editing.draft.fields.append(.init()) }
        }
    }

    /// Something saved that nobody has read here.
    @ViewBuilder private func kept(removed: Bool, change: (() -> Void)? = nil, remove: @escaping () -> Void, back: @escaping () -> Void) -> some View {
        if removed {
            HStack {
                Label("Deleted when you save", systemImage: "trash").foregroundStyle(.red)
                Spacer(minLength: 8)
                Button("Undo", action: back)
            }
            .buttonStyle(.borderless)
        } else {
            HStack(spacing: 20) {
                Text("Not changed").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let change { Button("Change", action: change) }
                Button("Delete", role: .destructive, action: remove)
            }
            .buttonStyle(.borderless)
        }
    }
    private func minus(_ name: LocalizedStringKey, _ act: @escaping () -> Void) -> some View {
        Button(name, systemImage: "minus.circle", role: .destructive, action: act).labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}

/// Reads the QR code that a site shows for its one-time codes.
private struct CodePage: View {
    let found: (String) -> Void
    @State private var other = false

    var body: some View {
        Form {
            CameraSection(found: { text in
                if text.lowercased().hasPrefix("otpauth://") { found(text) } else { other = true }
            })
            if other { Section { Problem(text: String(localized: "This isn’t a QR code for one-time codes. The site shows it where you turn on two-step sign-in.")) } }
        }
        .navigationTitle("One-time code").navigationBarTitleDisplayMode(.inline)
    }
}

private extension Kind.Part {
    var keyboard: UIKeyboardType {
        switch name {
        case "cc-exp", "postal-code": .numbersAndPunctuation
        case "tel": .phonePad
        case "email": .emailAddress
        default: .default
        }
    }
}

private extension View {
    /// Typed as it is, without help from the keyboard.
    func exact(_ keyboard: UIKeyboardType) -> some View { textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(keyboard) }
}
