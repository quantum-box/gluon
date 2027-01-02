import GluonCore
import PhotosUI
import QuickLook
import SwiftUI

struct ItemList: View {
    let model: VaultModel
    @State private var search = ""

    var body: some View {
        let found = Index(model.items.filter(model.isListed)).found(search)
        let first = model.filter == .all && search.isEmpty ? found.filter(\.shelf.favorite) : []
        List {
            if model.filter == .all, search.isEmpty, !model.items.isEmpty { Section { NavigationLink(value: Stop.check) { CheckRow(count: model.items.filter { !$0.damaged && !model.advice($0).isEmpty }.count) } } }
            if first.isEmpty { Section { rows(found) } footer: { note } } else {
                Section { rows(first) } header: { Text(verbatim: Filter.favorites.name) }
                Section { rows(found.filter { !$0.shelf.favorite }) } header: { Text("Other items") } footer: { note }
            }
        }
        // By its number, so that a page stays open when its row moves or leaves the list.
        .navigationDestination(for: Stop.self) { stop in
            switch stop {
            case .item(let id): if let item = model.items.first(where: { $0.id == id }) { ItemPage(model: model, item: item) }
            case .check: CheckPage(model: model)
            }
        }
        .refreshable { await model.syncNow() }
        .overlay {
            if model.items.isEmpty { ContentUnavailableView("No items", systemImage: "key", description: model.sync == nil ? Text("The backup had no items in it.") : Text("Items from your Mac appear here once you connect it and it’s unlocked.")) } else if found.isEmpty {
                if search.isEmpty { ContentUnavailableView("Nothing here", systemImage: "tray") } else { ContentUnavailableView.search(text: search) }
            }
        }
        .searchable(text: $search, prompt: "Name, user name, site or tag").textInputAutocapitalization(.never).autocorrectionDisabled()
        .onChange(of: search) { model.touched() }
        .onChange(of: model.filter) { model.touched() }
    }

    private func rows(_ items: [Item]) -> some View {
        ForEach(items) { item in
            NavigationLink(value: Stop.item(item.id)) { ItemRow(item: item, model: model) }
                .contextMenu { ItemActions(model: model, item: item) }
                .swipeActions(edge: .leading) {
                    if item.hasSecret, !item.damaged { Button("Copy", systemImage: "doc.on.doc") { Task { await model.copy(item, .secret) } }.tint(Color.fill) }
                }
        }
    }
    @ViewBuilder private var note: some View { if search.isEmpty { TrialNote().padding(.top, 8) } }
}

/// Which items the list shows.
struct FilterMenu: View {
    @Bindable var model: VaultModel
    let empty: () -> Void
    /// Nil is a new one.
    let name: (Space?) -> Void
    let drop: (Space) -> Void
    let share: (Space) -> Void

    var body: some View {
        let live = model.items.filter { !$0.shelf.isAway }
        let tags = model.items.tags
        Menu {
            Picker("Show items", selection: $model.filter) {
                row(.all, "tray.full")
                row(.favorites, "star")
                if model.spaces.count > 1 { Section { ForEach(model.spaces) { row(.space($0), model.isShared($0) ? "person.2" : "square.stack") } } }
                if model.filter == .attention || live.contains(where: { !model.advice($0).isEmpty }) { row(.attention, "exclamationmark.shield") }
                if model.filter == .codes || live.contains(where: { model.reviews[$0.id]?.lacksCode == true }) { row(.codes, "clock.badge.checkmark") }
                Section { ForEach(Kind.allCases.filter { k in live.contains { $0.kind == k && !$0.damaged } }, id: \.self) { row(.kind($0), $0.picture) } }
                if !tags.isEmpty { Section { ForEach(tags, id: \.self) { row(.tag($0), "tag") } } }
                Section {
                    row(.archive, "archivebox")
                    row(.trash, "trash")
                }
            }
            if model.canEdit { Section {
                Button("New vault", systemImage: "plus.square.on.square") { name(nil) }
                if case .space(let s) = model.filter {
                    if model.canShare(s) { Button("Share this vault", systemImage: "person.badge.plus") { share(s) } }
                    if !s.isTheirs { Button("Rename this vault", systemImage: "pencil") { name(s) } }
                    if model.canDrop(s) { Button("Delete this vault", systemImage: "trash", role: .destructive) { drop(s) } }
                }
            } }
            Picker("Sort by", selection: $model.order) { ForEach(Order.allCases) { Text(verbatim: $0.name).tag($0) } }.pickerStyle(.menu)
            if model.filter == .trash, model.canEdit, model.items.contains(where: { $0.shelf.trashed != nil }) { Button("Empty the trash", systemImage: "trash", role: .destructive, action: empty) }
        } label: {
            Label("Show items", systemImage: model.filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityValue(Text(verbatim: model.filter.name))
    }
    private func row(_ f: Filter, _ symbol: String) -> some View { Label { Text(verbatim: f.name) } icon: { Image(systemName: symbol) }.tag(f) }
}

/// How the passwords are, in one line.
private struct CheckRow: View {
    let count: Int
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: count == 0 ? "checkmark.shield" : "exclamationmark.shield").font(.title3).foregroundStyle(count == 0 ? Color.mark : .orange).frame(width: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Security check")
                (count == 0 ? Text("No problems found") : Text("Items to look at: \(String(count))")).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct ItemRow: View {
    let item: Item
    /// Only where it also offers what to do with the item.
    var model: VaultModel?
    var body: some View {
        HStack(spacing: 14) {
            ItemBadge(item: item)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name).lineLimit(1)
                let more = item.username.isEmpty ? item.sites.first?.parts.host ?? "" : item.username.visible
                if !more.isEmpty { Text(verbatim: more).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 8)
            if item.shelf.favorite {
                Image(systemName: "star.fill").imageScale(.small).foregroundStyle(Color.mark).accessibilityLabel("Favorite")
            }
            if let model, !item.damaged {
                Menu("Actions", systemImage: "ellipsis") { ItemActions(model: model, item: item) }
                    .labelStyle(BigIcon()).buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

extension Item {
    var picture: String {
        damaged ? "exclamationmark.triangle" : kind.picture
    }
}
private extension Kind {
    var picture: String {
        switch self {
        case .login: "person.crop.circle"
        case .note: "note.text"
        case .token: "curlybraces"
        case .sshKey: "terminal"
        case .card: "creditcard"
        case .address: "house"
        }
    }
}

struct ItemPage: View {
    let model: VaultModel
    private let given: Item
    @State private var shown: [SecretPart: String] = [:]
    @State private var deleting = false
    @State private var tagging = false
    @State private var moving = false
    @State private var files: [ItemFile] = []
    /// Shown in letters that can be read from afar.
    @State private var large: Large?
    /// The Mac may have changed it meanwhile.
    private var item: Item { model.items.first { $0.id == given.id } ?? given }

    init(model: VaultModel, item: Item) { (self.model, given) = (model, item) }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    ItemBadge(item: item, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.name).font(.title3.bold())
                        if !item.damaged { Text(verbatim: item.kind.name).font(.subheadline).foregroundStyle(.secondary) }
                        if model.spaces.count > 1, let space = model.spaces.first(where: { $0.id == item.shelf.space }) { HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "square.stack").accessibilityLabel("Vault")
                            Text(verbatim: space.name)
                        }.font(.subheadline).foregroundStyle(.secondary).padding(.top, 4) }
                        if !item.shelf.tags.isEmpty { HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "tag").accessibilityLabel("Tags")
                            Text(verbatim: item.shelf.tags.map(\.visible).joined(separator: ", "))
                        }.font(.subheadline).foregroundStyle(.secondary).padding(.top, 4) }
                    }
                }
                if let left = item.daysLeftInTrash() { Label("In the trash. It’s deleted for good in \(String(left)) days.", systemImage: "trash").font(.subheadline) } else if item.shelf.archived { Label("In the archive. It isn’t filled in anywhere.", systemImage: "archivebox").font(.subheadline) }
                ForEach(model.advice(item), id: \.self) { text in
                    Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.shield").foregroundStyle(.orange) }.font(.subheadline)
                }
                if let offer = item.offer(model.reviews[item.id]) { Label { Text(verbatim: offer) } icon: { Image(systemName: "clock.badge.checkmark") }.font(.subheadline).foregroundStyle(.secondary) }
            }
            if item.damaged {
                Section { Text("This item can’t be read. Look at it on your Mac.") }
            } else {
                Section {
                    if !item.username.isEmpty { plain([.card, .address].contains(item.kind) ? Text(verbatim: item.kind.usernameName) : Text("User name"), item.username.visible, copying: item.username) }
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
                FilesSection(model: model, item: item, files: files)
                if item.shelf.hasEarlier {
                    Section {
                        DisclosureGroup("What was there before") {
                            ForEach(Array(item.shelf.earlier.enumerated()), id: \.offset) { i, until in
                                secret(.earlier(i), Text("Until \(until.formatted(date: .abbreviated, time: .omitted))"))
                            }
                            ForEach(Array(item.shelf.replaced.enumerated()), id: \.offset) { i, r in
                                secret(.replaced(i), Text(verbatim: item.name(of: .replaced(i)) + " · ") + Text("Until \(r.until.formatted(date: .abbreviated, time: .omitted))"))
                            }
                        }
                    }
                }
                if item.shelf.trashed == nil, let sync = model.sync, let s = sync.sharing { SharingSection(model: model, sync: sync, item: item, sharing: s) }
            }
            if model.canChange(item), item.shelf.trashed != nil {
                Section { Button("Put back", systemImage: "arrow.uturn.backward") { Task { await model.trash(item) } } }
            } else if model.canEdit, !item.damaged {
                Section {
                    Button("Tags", systemImage: "tag") { tagging = true }
                    if !model.places(for: item).isEmpty { Button("Move to another vault", systemImage: "square.stack") { moving = true } }
                    Button("Duplicate", systemImage: "plus.square.on.square") { Task { await model.duplicate(item) } }
                    if item.shelf.archived {
                        Button("Take out of the archive", systemImage: "tray.and.arrow.up") { Task { await model.arrange(item, said: String(localized: "It’s back among your items")) { $0.archived = false } } }
                    } else {
                        Button("Move to the archive", systemImage: "archivebox") { Task { await model.arrange(item, said: String(localized: "Moved to the archive. It’s no longer filled in anywhere.")) { $0.archived = true } } }
                    }
                }
            }
            if model.canChange(item) {
                if item.damaged || item.shelf.trashed != nil { Section {
                    Button("Delete for good", role: .destructive) { deleting = true }
                        .confirmationDialog("Delete “\(item.name)”?", isPresented: $deleting, titleVisibility: .visible) {
                            Button("Delete", role: .destructive) { Task { await model.delete(item) } }
                        } message: { Text(verbatim: item.lostByDeleting) }
                } footer: { Text("It’s deleted on your other devices too.") } } else {
                    Section { Button("Move to the trash", role: .destructive) { Task { await model.trash(item) } } } footer: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("You can put it back for \(String(Shelf.daysInTrash)) days.")
                            if let dates = item.dates { Text(verbatim: dates) }
                        }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.canEdit, !item.damaged {
                Button(item.shelf.favorite ? "Remove from favorites" : "Add to favorites", systemImage: item.shelf.favorite ? "star.fill" : "star") { Task { await model.arrange(item) { $0.favorite.toggle() } } }
                if model.canChange(item) { Button("Edit") { model.edit(item) } }
            }
        }
        // While the vault is locked it is out of sight.
        .sheet(isPresented: Binding(get: { tagging && model.step == .open }, set: { tagging = $0 })) { TagPage(model: model, item: item).tint(Color.mark) }
        .sheet(isPresented: Binding(get: { moving && model.step == .open }, set: { moving = $0 })) { SpacePage(model: model, item: item).tint(Color.mark) }
        .sheet(item: Binding(get: { model.step == .open ? large : nil }, set: { large = $0 })) { LargePage(large: $0).tint(Color.mark) }
        .onAppear { model.touched() }
        // Also when another device brought one.
        .task(id: model.taken) { if !item.damaged { files = await model.files(item) } }
        .onDisappear { shown = [:] }
        .onChange(of: item.revision) { shown = [:] }
    }

    private func plain(_ name: Text, _ value: String, copying: String) -> some View {
        row(name) { Text(verbatim: value).textSelection(.enabled) } tap: { model.put(copying) } actions: { copyButton { model.put(copying) } }
    }
    private func secret(_ part: SecretPart, _ name: Text? = nil) -> some View {
        row(name ?? Text(verbatim: item.name(of: part))) {
            if let s = shown[part] { Text(verbatim: s).font(part == .notes ? .body : .body.monospaced()).textSelection(.enabled) } else { Dots() }
        } tap: { Task { await model.copy(item, part) } } actions: {
            Button(shown[part] == nil ? "Show" : "Hide", systemImage: shown[part] == nil ? "eye" : "eye.slash") {
                if shown[part] != nil { shown[part] = nil } else {
                    Task {
                        let asked = item
                        let value = await model.reveal(asked, part)
                        if asked.revision == item.revision { shown[part] = value }
                    }
                }
            }
            if part == .secret, item.kind != .sshKey {
                Button("Large type", systemImage: "textformat.size.larger") {
                    Task { if let value = await model.reveal(item, part) { large = Large(name: item.name(of: part), text: value) } }
                }
            }
            copyButton { Task { await model.copy(item, part) } }
        }
    }
}

/// The files that belong to the item.
struct FilesSection: View {
    let model: VaultModel
    let item: Item
    let files: [ItemFile]
    @State private var choosing = false
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var opened: URL?
    @State private var deleting: ItemFile?

    var body: some View {
        // Nothing of it while there is nothing to show or to do: a section that is empty takes room.
        if !files.isEmpty || model.canChange(item) && item.shelf.trashed == nil {
            Section {
                ForEach(files) { f in
                    Button { Task { opened = await model.open(f, of: item) } } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(verbatim: f.name.visible)
                                (f.whole ? Text(verbatim: f.sizeText) : Text("Still on its way from another device")).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "doc") }
                    }
                    .disabled(!f.whole)
                    .swipeActions(allowsFullSwipe: false) { if model.canChange(item) { Button("Delete", systemImage: "trash", role: .destructive) { deleting = f } } }
                }
                if model.canChange(item), item.shelf.trashed == nil {
                    Menu("Add a file", systemImage: "paperclip") {
                        Button("From Files", systemImage: "folder") { choosing = true }
                        Button("From Photos", systemImage: "photo") { choosingPhoto = true }
                    }
                }
            } header: { if !files.isEmpty { Text("Files") } }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.item]) { if case .success(let file) = $0 { Task { await model.attach(file, to: item) } } }
            .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
            .onChange(of: photo) { add(photo) }
            .quickLookPreview(Binding { model.step == .open ? opened : nil } set: { opened = $0 })
            .onChange(of: opened) { if opened == nil { VaultModel.dropOpened() } }
            .confirmationDialog("Delete this file?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, titleVisibility: .visible, presenting: deleting) { f in
                Button("Delete", role: .destructive) { Task { await model.remove(f, of: item) } }
            } message: { f in Text("This deletes “\(f.name.visible)” on your other devices too. It can’t be undone.") }
        }
    }

    private func add(_ p: PhotosPickerItem?) {
        guard let p else { return }
        photo = nil
        Task {
            guard let data = try? await p.loadTransferable(type: Data.self) else { return model.tell(String(localized: "Couldn’t read that file.")) }
            await model.attach(photo: data, ending: p.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg", to: item)
        }
    }
}

/// Moves one item into another vault, which can also be a new one.
struct SpacePage: View {
    let model: VaultModel
    let item: Item
    @State private var draft: SpaceDraft
    @Environment(\.dismiss) private var dismiss

    init(model: VaultModel, item: Item) {
        (self.model, self.item) = (model, item)
        _draft = State(initialValue: SpaceDraft(item, among: model.places(for: item)))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Vault", selection: $draft.chosen) {
                        ForEach(draft.all) { Text(verbatim: $0.name).tag($0.id) }
                    }.pickerStyle(.inline).labelsHidden().disabled(draft.isTyping)
                }
                Section { TextField("New vault", text: $draft.new).autocorrectionDisabled() } footer: {
                    if !draft.isReady { Text("The name of a vault can have up to \(String(Shelf.longestTag)) characters.") } else if draft.result == nil { UpdateFirst() }
                }
            }
            .navigationTitle("Vault").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move") {
                        dismiss()
                        Task { await model.move(item, draft) }
                    }.disabled(!draft.isReady)
                }
            }
        }
        .onChange(of: draft) { model.touched() }
    }
}

/// The name of a vault is something that older versions do not know (docs/adr/0017-vaults.md).
private struct UpdateFirst: View {
    var body: some View { Text("Update Gluon on all your devices first. An older version cannot open your items once you have made a vault.") }
}

/// Makes a vault, or gives one another name.
struct SpaceNamePage: View {
    let model: VaultModel
    @State private var draft: SpaceName
    @Environment(\.dismiss) private var dismiss

    init(model: VaultModel, space: Space?) {
        self.model = model
        _draft = State(initialValue: SpaceName(space, among: model.spaces))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name, such as “Work”", text: $draft.new).autocorrectionDisabled() } footer: {
                    if draft.isTaken { Text("There is already a vault with this name.") }
                    if draft.isTooLong { Text("The name of a vault can have up to \(String(Shelf.longestTag)) characters.") }
                }
                if draft.space == nil { Section {} footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Vaults keep apart what you look at, such as work and personal. They all open with the same password.")
                        UpdateFirst()
                    }
                } }
            }
            .navigationTitle(draft.space == nil ? "New vault" : "Rename this vault").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        dismiss()
                        Task { await model.name(draft) }
                    }.disabled(!draft.isReady)
                }
            }
        }
        .onChange(of: draft) { model.touched() }
    }
}

/// Chooses among the tags in use, or makes a new one.
struct TagPage: View {
    let model: VaultModel
    let item: Item
    @State private var draft: TagDraft
    @Environment(\.dismiss) private var dismiss

    init(model: VaultModel, item: Item) {
        (self.model, self.item) = (model, item)
        _draft = State(initialValue: TagDraft(item, among: model.items.tags))
    }

    var body: some View {
        NavigationStack {
            Form {
                if !draft.all.isEmpty {
                    Section { ForEach(draft.all, id: \.self) { t in Toggle(isOn: Binding { draft.chosen.contains(t) } set: { draft.choose(t, $0) }) { Text(verbatim: t.visible) } } }
                }
                Section {
                    HStack {
                        TextField("New tag", text: $draft.new).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done).onSubmit { draft.add() }
                        Button("Add") { draft.add() }.buttonStyle(.borderless).disabled(!draft.isUsable)
                    }
                } footer: {
                    if draft.isTyping, !draft.isUsable { Text("A tag can have up to \(String(Shelf.longestTag)) characters.") } else if draft.result.count > Shelf.mostTags { Text("An item can have up to \(String(Shelf.mostTags)) tags.") }
                }
            }
            .navigationTitle("Tags").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let tags = draft.result
                        dismiss()
                        Task { await model.arrange(item) { $0.tags = tags } }
                    }.disabled(!draft.isReady)
                }
            }
        }
        .onChange(of: draft) { model.touched() }
    }
}

@MainActor private func row(_ name: Text, @ViewBuilder _ value: () -> some View, tap: @escaping () -> Void, @ViewBuilder actions: () -> some View) -> some View {
    HStack(spacing: 4) {
        VStack(alignment: .leading, spacing: 4) {
            name.font(.subheadline).foregroundStyle(.secondary)
            value()
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect).onTapGesture(perform: tap)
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
            if let code { CodeText(code: code) } else { Dots() }
        } tap: { copy() } actions: { copyButton { copy() } }
        .task(id: item.revision) { await model.follow(item) { code = $0 } }
    }
    private func copy() { Task { await model.copyCode(item) } }
}
