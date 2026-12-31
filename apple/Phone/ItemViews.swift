import GluonCore
import SwiftUI

struct ItemList: View {
    let model: VaultModel
    @State private var search = ""

    var body: some View {
        let found = Index(model.items).found(search)
        List {
            Section {
                ForEach(found) { item in
                    NavigationLink { ItemPage(model: model, item: item) } label: { ItemRow(item: item) }
                }
            } footer: { if search.isEmpty { TrialNote().padding(.top, 8) } }
        }
        .overlay {
            if model.items.isEmpty { ContentUnavailableView("No items", systemImage: "key", description: model.sync == nil ? Text("The backup had no items in it.") : Text("Items from your Mac appear here once you connect it and it’s unlocked.")) } else if found.isEmpty { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search, prompt: "Name, user name or site").textInputAutocapitalization(.never).autocorrectionDisabled()
        .onChange(of: search) { model.touched() }
    }
}

private struct ItemRow: View {
    let item: Item
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: item.picture).foregroundStyle(Color.mark).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name).lineLimit(1)
                let more = item.username.isEmpty ? item.sites.first?.parts.host ?? "" : item.username.visible
                if !more.isEmpty { Text(verbatim: more).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
        }
        .padding(.vertical, 2)
    }
}

extension Item {
    var picture: String {
        if damaged { return "exclamationmark.triangle" }
        return switch kind {
        case .login: "person.crop.circle"
        case .note: "note.text"
        case .token: "curlybraces"
        case .sshKey: "terminal"
        }
    }
}

struct ItemPage: View {
    let model: VaultModel
    private let given: Item
    @State private var shown: [SecretPart: String] = [:]
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss
    /// The Mac may have changed it meanwhile.
    private var item: Item { model.items.first { $0.id == given.id } ?? given }

    init(model: VaultModel, item: Item) { (self.model, given) = (model, item) }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: item.picture).font(.title).foregroundStyle(Color.mark).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.name).font(.title3.bold())
                        if !item.damaged { Text(verbatim: item.kind.name).font(.subheadline).foregroundStyle(.secondary) }
                    }
                }
            }
            if item.damaged {
                Section { Text("This item can’t be read. Look at it on your Mac.") }
            } else {
                Section {
                    if !item.username.isEmpty { plain(Text("User name"), item.username.visible, copying: item.username) }
                    if item.hasSecret { secret(.secret) }
                    if item.hasCode { CodeRow(model: model, item: item) }
                }
                if !item.sites.isEmpty {
                    Section("Sites") {
                        ForEach(Array(item.sites.enumerated()), id: \.offset) { _, s in
                            if let link = s.link { Link(destination: link) { Label { Text(verbatim: s.parts.host + s.parts.path) } icon: { Image(systemName: "safari") } } } else { Text(verbatim: s.parts.host + s.parts.path) }
                        }
                    }
                }
                if !item.passkeys.isEmpty {
                    Section("Passkeys") {
                        ForEach(Array(item.passkeys.enumerated()), id: \.offset) { _, k in Label { Text(verbatim: k.spoken) } icon: { Image(systemName: "person.badge.key") } }
                    }
                }
                if !item.fields.isEmpty { Section("More") { ForEach(item.fields.indices, id: \.self) { secret(.field($0)) } } }
                if item.hasNotes { Section { secret(.notes) } }
                if let sync = model.sync, let s = sync.sharing { SharingSection(model: model, sync: sync, item: item, sharing: s) }
            }
            if model.canEdit {
                Section {
                    Button("Delete item", role: .destructive) { deleting = true }
                        .confirmationDialog("Delete “\(item.name)”?", isPresented: $deleting, titleVisibility: .visible) {
                            Button("Delete", role: .destructive) { Task { await model.delete(item) } }
                        } message: { Text(verbatim: item.lostByDeleting) }
                } footer: { Text("It’s deleted on your other devices too.") }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if model.canEdit, !item.damaged { Button("Edit") { model.edit(item) } } }
        // Deleted, here or on another device.
        .onChange(of: model.items.contains { $0.id == given.id }) { _, there in if !there, model.step == .open { dismiss() } }
        .onAppear { model.touched() }
        .onDisappear { shown = [:] }
        .onChange(of: item.revision) { shown = [:] }
    }

    private func plain(_ name: Text, _ value: String, copying: String) -> some View {
        row(name) { Text(verbatim: value).textSelection(.enabled) } actions: { copyButton { model.put(copying) } }
    }
    private func secret(_ part: SecretPart) -> some View {
        row(Text(verbatim: item.name(of: part))) {
            if let s = shown[part] { Text(verbatim: s).font(part == .notes ? .body : .body.monospaced()).textSelection(.enabled) } else { Dots() }
        } actions: {
            Button(shown[part] == nil ? "Show" : "Hide", systemImage: shown[part] == nil ? "eye" : "eye.slash") {
                if shown[part] != nil { shown[part] = nil } else {
                    Task {
                        let asked = item
                        let value = await model.reveal(asked, part)
                        if asked.revision == item.revision { shown[part] = value }
                    }
                }
            }
            copyButton { Task { await model.copy(item, part) } }
        }
    }
}

@MainActor private func row(_ name: Text, @ViewBuilder _ value: () -> some View, @ViewBuilder actions: () -> some View) -> some View {
    HStack(spacing: 4) {
        VStack(alignment: .leading, spacing: 4) {
            name.font(.subheadline).foregroundStyle(.secondary)
            value()
        }
        Spacer(minLength: 8)
        // Each as large as a finger.
        HStack(spacing: 0, content: actions).labelStyle(BigIcon()).buttonStyle(.borderless)
    }
}
private struct BigIcon: LabelStyle {
    func makeBody(configuration c: Configuration) -> some View { c.icon.frame(width: 44, height: 44).contentShape(.rect) }
}
@MainActor private func copyButton(_ act: @escaping () -> Void) -> some View { Button("Copy", systemImage: "doc.on.doc", action: act) }
private struct Dots: View { var body: some View { Text(verbatim: "••••••••••").accessibilityLabel("Hidden") } }

/// The code changes by itself while it is looked at.
private struct CodeRow: View {
    let model: VaultModel
    let item: Item
    @State private var code: VaultModel.Code?

    var body: some View {
        row(Text("One-time code")) {
            if let code {
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    let left = max(0, Int(code.until.timeIntervalSince(t.date).rounded(.up)))
                    HStack(spacing: 10) {
                        Text(verbatim: code.text.spaced).font(.title3.monospacedDigit()).accessibilityLabel(Text(verbatim: code.text))
                        Text(verbatim: String(left)).font(.subheadline.monospacedDigit()).foregroundStyle(left <= 5 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    }
                }
            } else { Dots() }
        } actions: { copyButton { Task { if let c = await model.code(item) { model.put(c.text) } } } }
        .task(id: item.revision) {
            while !Task.isCancelled, let c = await model.code(item) {
                code = c
                try? await Task.sleep(for: .seconds(max(0.2, c.until.timeIntervalSinceNow)))
            }
            code = nil
        }
    }
}
private extension String {
    var spaced: String { count == 6 ? prefix(3) + " " + suffix(3) : self }
}
