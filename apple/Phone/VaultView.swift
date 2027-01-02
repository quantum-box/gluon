import GluonCore
import SwiftUI
import UniformTypeIdentifiers

/// The vault that gets a name. Nil is a new one.
private struct Naming: Identifiable {
    let space: Space?
    var id: String? { space?.id }
}

/// A page above the list of items.
enum Stop: Hashable { case item(Data), check }

struct VaultView: View {
    let model: VaultModel
    @State private var emptying = false
    @State private var naming: Naming?
    @State private var dropping: Space?
    @State private var sharing: Space?
    @State private var choosing = false
    @State private var removing = false
    @State private var connecting = false
    /// The page is to begin with the Secret Key.
    @State private var byKey = false
    /// The pages that are open, one on another.
    @State private var path: [Stop] = []

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle(model.step == .open && model.filter != .all ? Text(verbatim: model.filter.name) : Text("Items"))
                .toolbar {
                    if model.step == .open { ToolbarItem(placement: .topBarLeading) { FilterMenu(model: model, empty: { emptying = true }, name: { naming = Naming(space: $0) }, drop: { dropping = $0 }, share: { sharing = $0 }) } }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if model.canAdd { Button("New item", systemImage: "plus", action: model.add) }
                        if model.step == .open { Button("Lock", systemImage: "lock") { Task { await model.lockHere() } } }
                    }
                }
        }
        // Locked, or deleted here or on another device.
        .onChange(of: model.items.map(\.id)) { _, ids in
            path.removeAll {
                switch $0 {
                case .item(let id): !ids.contains(id)
                case .check: ids.isEmpty
                }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [VaultModel.backupType]) { if case .success(let file) = $0 { model.choose(file) } }
        .sheet(isPresented: $connecting, onDismiss: { byKey = false }) { if let s = model.sync { SyncPage(model: model, sync: s, byKey: byKey) } }
        .confirmationDialog("Delete everything in the trash?", isPresented: $emptying, titleVisibility: .visible) {
            Button("Delete for good", role: .destructive) { Task { await model.emptyTrash() } }
        } message: { Text("It’s deleted on your other devices too. This cannot be undone.") }
        // While the vault is locked it is out of sight.
        .sheet(item: Binding(get: { model.step == .open ? naming : nil }, set: { naming = $0 })) { SpaceNamePage(model: model, space: $0.space).tint(Color.mark) }
        .sheet(item: Binding(get: { model.step == .open ? sharing : nil }, set: { sharing = $0 })) { s in if let sync = model.sync { ShareSpacePage(model: model, sync: sync, space: s).tint(Color.mark) } }
        .confirmationDialog("Delete this vault?", isPresented: Binding { dropping != nil && model.step == .open } set: { if !$0 { dropping = nil } }, titleVisibility: .visible, presenting: dropping) { s in
            if model.items.contains(where: { $0.shelf.space == s.id }) {
                let first = (model.spaces.first ?? Space()).name
                if !s.isTheirs { Button("Keep its items in “\(first)”") { Task { await model.drop(s, trash: false) } } }
                Button("Put its items in the trash", role: .destructive) { Task { await model.drop(s, trash: true) } }
            } else { Button("Delete", role: .destructive) { Task { await model.drop(s, trash: s.isTheirs) } } }
        } message: { Text(verbatim: $0.name) }
        .confirmationDialog("Remove the vault from this iPhone?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await model.remove() } }
        } message: { Text("Only the copy on this iPhone is deleted. The vault on your Mac stays as it is.") }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .looking: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .empty: page { empty }
        case .locked: LockedView(model: model)
        case .open: ItemList(model: model)
        case .stuck(let why):
            page {
                Label(why, systemImage: "exclamationmark.triangle").font(.headline)
                Button("Remove from this iPhone", role: .destructive) { removing = true }.buttonStyle(.bordered).controlSize(.large)
            }
        }
    }
    private func page(@ViewBuilder _ inside: () -> some View) -> some View {
        ScrollView { VStack(alignment: .leading, spacing: 20, content: inside).padding(20).frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity) }
    }

    @ViewBuilder private var empty: some View {
        Text("Use your items on this iPhone").font(.title2.bold())
        if model.sync != nil {
            Text("Scan the QR code that Gluon shows on your Mac. After that, changes on your Mac arrive here by themselves.").foregroundStyle(.secondary)
            Button { connecting = true } label: { Label("Scan your Mac’s QR code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).tint(Color.fill).controlSize(.large)
            Button { (byKey, connecting) = (true, true) } label: { Label("Start with the Secret Key", systemImage: "key").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered).controlSize(.large)
            DisclosureGroup("Use a backup instead") { fromBackup.buttonStyle(.bordered).padding(.top, 12) }.tint(.secondary)
        } else { fromBackup.buttonStyle(.borderedProminent).tint(Color.fill) }
        if let p = model.problem { Problem(text: p) }
        TrialNote()
    }
    private var fromBackup: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("1. In Gluon on your Mac, choose “Make a Backup…”")
            Text("2. Send the file to this iPhone with AirDrop")
            Text("3. Open it with Gluon, or choose it below")
            Button { choosing = true } label: { Label("Choose a backup", systemImage: "folder").frame(maxWidth: .infinity) }.controlSize(.large).padding(.top, 8)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LockedView: View {
    let model: VaultModel
    @State private var password = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(Color.mark).padding(.top, 40).accessibilityHidden(true)
                Text("Gluon is locked").font(.title2.bold())
                SecretField(title: "Password of this iPhone’s vault", text: $password, submit: open)
                if let p = model.problem { Problem(text: p) }
                Button(action: open) { Group { if model.working { ProgressView() } else { Text("Open") } }.frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(Color.fill).disabled(password.isEmpty || model.working)
                if model.hasLatch {
                    Button { Task { await model.unlockByFace() } } label: { Label("Open with Face ID or Touch ID", systemImage: "faceid").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered).disabled(model.working)
                }
            }
            .controlSize(.large).padding(20).frame(maxWidth: 480).frame(maxWidth: .infinity)
        }
    }
    private func open() {
        let typed = password
        password = ""
        Task { await model.unlock(password: typed) }
    }
}

/// Not for the phone's own password manager, and with no spelling.
struct SecretField: View {
    let title: LocalizedStringKey
    @Binding var text: String
    /// A row of a form has a background already.
    var inForm = false
    var submit: () -> Void = {}
    @State private var shown = false

    var body: some View {
        HStack {
            Group { if shown { TextField(title, text: $text) } else { SecureField(title, text: $text) } }
                .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.go).onSubmit { if !text.isEmpty { submit() } }
            Button(shown ? "Hide" : "Show", systemImage: shown ? "eye.slash" : "eye") { shown.toggle() }.labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(inForm ? 0 : 12).background(inForm ? .clear : Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 10))
    }
}

struct BringView: View {
    let model: VaultModel
    let backup: VaultModel.Backup
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var same = true
    @State private var new = ""

    var body: some View {
        NavigationStack {
            Form {
                Section { SecretField(title: "Master password on your Mac", text: $password, inForm: true) } footer: { Text("The one from when the backup was made.") }
                Section {
                    Toggle("Use the same password on this iPhone", isOn: $same)
                    if !same { SecretField(title: "New password for this iPhone", text: $new, inForm: true) }
                } footer: { Text("You need it here once every 14 days. In between, Face ID or Touch ID opens the vault.") }
                if let p = model.problem { Section { Problem(text: p) } }
                Section {
                    Button { Task { await model.bring(backup, password: password, new: same ? password : new) } } label: {
                        Group { if model.working { ProgressView() } else { Text("Bring to this iPhone") } }.frame(maxWidth: .infinity)
                    }
                    .disabled(password.isEmpty || !same && new.isEmpty || model.working)
                } footer: { Text("Items on this iPhone are for reading. Changes on your Mac arrive when you bring a new backup.") }
            }
            .navigationTitle("Bring from your Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(model.working) } }
        }
        .interactiveDismissDisabled(model.working)
    }
}
