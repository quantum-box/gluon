import GluonCore
import SwiftUI

/// Which items the list shows. In the place of a sidebar, which would take a third column.
struct FilterMenu: View {
    @Bindable var model: AppModel
    /// Nil only for pictures.
    var desk: Desk?

    var body: some View {
        let live = model.items.filter { !$0.shelf.isAway }
        let kinds = Kind.allCases.filter { k in live.contains { $0.kind == k && !$0.damaged } }
        let attention = live.count(where: model.needsAttention)
        Menu {
            Picker(L("Show"), selection: $model.filter) {
                row(.all, "tray.full")
                row(.favorites, "star")
                if model.spaces.count > 1 {
                    Divider()
                    ForEach(model.spaces) { row(.space($0), isShared($0) ? "person.2" : "square.stack") }
                    Divider()
                }
                if attention > 0 || model.filter == .attention { Label(L("Needs Attention (\(attention))"), systemImage: "exclamationmark.shield").tag(Filter.attention) }
                if live.contains(where: { model.reviews[$0.id]?.lacksCode == true }) || model.filter == .codes { row(.codes, "clock.badge.checkmark") }
                Divider()
                ForEach(kinds) { row(.kind($0), nil) }
                if !model.tags.isEmpty {
                    Divider()
                    ForEach(model.tags, id: \.self) { row(.tag($0), "tag") }
                }
                Divider()
                row(.archive, "archivebox")
                row(.trash, "trash")
            }
            .pickerStyle(.inline).labelsHidden()
            Divider()
            SpaceItems(desk: desk)
            Divider()
            Picker(L("Sort By"), selection: $model.order) { ForEach(Order.allCases) { Text(verbatim: $0.name).tag($0) } }.pickerStyle(.menu)
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: model.filter.name).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .foregroundStyle(model.filter == .all ? Color.soft : .mark)
        .accessibilityLabel(L("Shown: \(model.filter.name)"))
    }

    private func isShared(_ s: Space) -> Bool { s.isTheirs || !model.sharing.given(s).isEmpty }
    @ViewBuilder private func row(_ f: Filter, _ symbol: String?) -> some View {
        if let symbol { Label(f.name, systemImage: symbol).tag(f) } else { Text(verbatim: f.name).tag(f) }
    }
}

/// What could be better about the item, and what to do.
struct AdviceLines: View {
    let model: AppModel
    let item: Item

    var body: some View {
        let all = advice, offer = item.offer(model.reviews[item.id])
        if !all.isEmpty || offer != nil {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(all, id: \.self) { text in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.shield").foregroundStyle(Color.warn).accessibilityHidden(true)
                        Text(verbatim: text).styled(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let offer {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "clock.badge.checkmark").foregroundStyle(Color.soft).accessibilityHidden(true)
                        Text(verbatim: offer).styled(.callout).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 12).accessibilityElement(children: .contain)
        }
    }
    private var advice: [String] {
        guard !item.shelf.isAway else { return [] }
        return item.advice(model.reviews[item.id])
            + item.rules.filter { $0.isEnding() }.map(ending)
    }
    private func ending(_ r: Rule) -> String {
        guard let left = r.daysLeft(), left > 0 else { return L("The rule “\(r.shortName)” has ended. Renew it below if you still need it, or stop it.") }
        return L("The rule “\(r.shortName)” works for \(left) more days. Renew it below if you still need it.")
    }
}

/// The files that belong to the item.
struct FilesSection: View {
    let model: AppModel
    let desk: Desk
    let item: Item
    @State private var files = [ItemFile]()
    @State private var chooser = Chooser()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(files) { f in
                FieldRow(L("File")) {
                    VStack(alignment: .leading, spacing: 3) {
                        Stored(f.name.visible)
                        Text(verbatim: f.whole ? f.sizeText : L("Still on its way from another device")).help()
                    }
                } action: {
                    IconButton("square.and.arrow.down", L("Save “\(f.name.visible.short(40))” Outside the Vault…")) { save(f) }.disabled(!f.whole)
                    IconButton("trash", L("Delete “\(f.name.visible.short(40))”")) { Task { await model.removeFileAsked(item, f) } }.disabled(!desk.canChange)
                }
            }
            if item.shelf.trashed == nil { TextButton(L("Add a File…")) { add() }.disabled(!desk.canChange || chooser.isOpen).padding(.vertical, 10) }
        }
        // Also when another device brought one.
        .task(id: [item.id, Data(String(model.refreshed).utf8)]) { files = (try? await model.files(item)) ?? [] }
        .onDisappear { chooser.close() }
    }

    private func add() {
        Task { if let file = await chooser.file() { await model.addFileAsked(item, file) } }
    }
    private func save(_ f: ItemFile) {
        Task {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = f.safeName
            panel.message = L("Outside the vault the file is not encrypted.")
            if let place = await chooser.ask(panel) { await model.saveFileAsked(item, f, to: place) }
        }
    }
}

/// What was there before: a password for a site that did not take the new one, or something changed by mistake.
struct EarlierSection: View {
    let model: AppModel
    let desk: Desk
    let item: Item
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").imageScale(.small)
                    Text(L("What Was There Before (\(item.shelf.earlier.count + item.shelf.replaced.count))"))
                }
                .foregroundStyle(Color.soft).contentShape(.rect)
            }
            .buttonStyle(.plain).padding(.vertical, 10).accessibilityValue(open ? L("Open") : L("Closed"))
            if open {
                Hairline()
                ForEach(Array(item.shelf.earlier.enumerated()), id: \.offset) { i, until in row(.earlier(i), until) }
                ForEach(Array(item.shelf.replaced.enumerated()), id: \.offset) { i, r in row(.replaced(i), r.until) }
                TextButton(L("Delete All of This…")) { desk.forgetEarlier() }.disabled(!desk.canSave).padding(.vertical, 10)
            }
        }
    }
}

private extension EarlierSection {
    func row(_ part: SecretPart, _ until: Date) -> some View {
        let shown = model.revealed[part], name = item.name(of: part)
        return FieldRow(L("Until \(until.formatted(date: .abbreviated, time: .omitted))")) {
            VStack(alignment: .leading, spacing: 3) {
                if case .replaced = part { Text(verbatim: name).help() }
                if let shown { Stored(shown, mono: part.isPassword) } else { Hidden(name: name) }
            }
        } action: {
            IconButton(shown == nil ? "eye" : "eye.slash", shown == nil ? L("Show \(name)") : L("Hide \(name)")) { desk.show(part) }
            IconButton("doc.on.doc", L("Copy \(name)")) { desk.copy(part) }
        }
    }
}
private extension SecretPart { var isPassword: Bool { if case .earlier = self { true } else { false } } }

/// Chooses among the tags in use, or makes a new one.
struct TagSheet: View {
    let model: AppModel
    let item: Item
    @State private var draft: TagDraft
    @State private var asking: Asking
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, item: Item) {
        (self.model, self.item) = (model, item)
        _draft = State(initialValue: TagDraft(item, among: model.tags))
        _asking = State(initialValue: model.newAsking())
    }

    private var ready: Bool { draft.isReady && !saving }

    var body: some View {
        SheetPage(title: L("Tags of “\(item.shortName)”"), width: 420) {
            if !draft.all.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(draft.all, id: \.self) { t in
                        Toggle(isOn: Binding { draft.chosen.contains(t) } set: { draft.choose(t, $0) }) { Text(verbatim: t.visible) }.toggleStyle(.checkbox)
                    }
                }
            }
            HStack(spacing: 8) {
                Plain(L("New Tag"), $draft.new, prompt: L("New Tag"))
                SideButton(L("Add")) { draft.add() }.fixedSize().disabled(!draft.isUsable)
            }
            if draft.isTyping, !draft.isUsable { Text(L("A tag can have up to \(Shelf.longestTag) characters")).help() }
            if draft.result.count > Shelf.mostTags { Text(L("An item can have up to \(Shelf.mostTags) tags")).help() }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            MainButton(L("Save"), key: "↩", busy: saving) { save() }.keyboardShortcut(.defaultAction).disabled(!ready)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
    }

    private func save() {
        guard ready else { return }
        var shelf = item.shelf
        shelf.tags = draft.result
        guard shelf != item.shelf else { return dismiss() }
        saving = true
        Task {
            let done = await asking.quietly { [shelf] in try await model.arrange(item, shelf) }
            saving = false
            if done { dismiss() }
        }
    }
}

/// Moves one item into another vault, which can also be a new one.
struct SpaceSheet: View {
    let model: AppModel
    let item: Item
    @State private var draft: SpaceDraft
    @State private var asking: Asking
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, item: Item) {
        (self.model, self.item) = (model, item)
        _draft = State(initialValue: SpaceDraft(item, among: model.sharing.places(for: item, among: model.spaces)))
        _asking = State(initialValue: model.newAsking())
    }

    private var ready: Bool { draft.isReady && !saving }

    var body: some View {
        SheetPage(title: L("Vault of “\(item.shortName)”"), width: 420) {
            Picker(L("Vault"), selection: $draft.chosen) {
                ForEach(draft.all) { Text(verbatim: $0.name).tag($0.id) }
            }
            .pickerStyle(.radioGroup).labelsHidden().disabled(draft.isTyping)
            Plain(L("New Vault"), $draft.new, prompt: L("New Vault, such as “Work”"))
            if !draft.isReady { Text(L("The name of a vault can have up to \(Shelf.longestTag) characters")).help() } else if draft.result == nil { UpdateFirst() }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            MainButton(L("Move"), key: "↩", busy: saving) { save() }.keyboardShortcut(.defaultAction).disabled(!ready)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
    }

    private func save() {
        guard ready else { return }
        saving = true
        Task {
            let done = await model.moveAsked(item, draft, with: asking)
            saving = false
            if done { dismiss() }
        }
    }
}

/// The name of a vault is something that older versions do not know (docs/adr/0017-vaults.md).
private struct UpdateFirst: View {
    var body: some View { Text(L("If you use Gluon on other devices, update it on all of them first. An older version cannot open your items once you have made a vault.")).help() }
}

/// Makes a vault, or gives one another name.
struct SpaceNameSheet: View {
    let model: AppModel
    @State private var draft: SpaceName
    @State private var asking: Asking
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, space: Space?) {
        self.model = model
        _draft = State(initialValue: SpaceName(space, among: model.spaces))
        _asking = State(initialValue: model.newAsking())
    }

    private var ready: Bool { draft.isReady && !saving }

    var body: some View {
        SheetPage(title: draft.space.map { L("Rename “\($0.name.short(24))”") } ?? L("New Vault"), width: 420) {
            Plain(L("Name"), $draft.new, prompt: L("Such as “Work”"))
            if draft.isTaken { Text(L("There is already a vault with this name")).help() }
            if draft.isTooLong { Text(L("The name of a vault can have up to \(Shelf.longestTag) characters")).help() }
            if draft.space == nil {
                Text(L("Vaults keep apart what you look at, such as work and personal. They all open with the same password.")).help()
                UpdateFirst()
            }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            MainButton(draft.space == nil ? L("Make It") : L("Save"), key: "↩", busy: saving) { save() }.keyboardShortcut(.defaultAction).disabled(!ready)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
    }

    private func save() {
        guard ready else { return }
        saving = true
        Task {
            let done = await model.nameAsked(draft, with: asking)
            saving = false
            if done { dismiss() }
        }
    }
}

/// Nothing is lost when a vault goes, so the choice is only where its items go.
struct DropSpaceSheet: View {
    let model: AppModel
    let space: Space
    @State private var trash = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let count = model.items.count { $0.shelf.space == space.id }, first = model.spaces.first { $0.isFirst } ?? Space()
        SheetPage(title: L("Delete “\(space.name.short(24))”?"), width: 420) {
            if count == 0 { Text(L("There is nothing in this vault.")).fixedSize(horizontal: false, vertical: true) } else if space.isTheirs {
                Text(L("This vault is no longer shared with you. What is still in it goes to the trash for \(Shelf.daysInTrash) days.")).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("There are \(count) items in this vault.")).fixedSize(horizontal: false, vertical: true)
                Picker(L("Its Items"), selection: $trash) {
                    Text(L("Move them to “\(first.name.short(24))”")).tag(false)
                    Text(L("Put them in the trash for \(Shelf.daysInTrash) days")).tag(true)
                }
                .pickerStyle(.radioGroup).labelsHidden()
            }
            if !model.sharing.given(space).isEmpty { Text(L("It also disappears for the people you share it with.")).fixedSize(horizontal: false, vertical: true) }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction)
            MainButton(L("Delete the Vault"), key: "↩") {
                dismiss()
                Task { await model.dropAsked(space, trash: trash || space.isTheirs) }
            }.keyboardShortcut(.defaultAction)
        } told: {}
    }
}

/// From which vaults this Mac offers something by itself. Nothing is shown while there is only one.
struct SpaceSettings: View {
    let model: AppModel

    var body: some View {
        // What is in the first one is always offered.
        let others = model.spaces.filter { !$0.isFirst }
        if model.phase == .open, !others.isEmpty {
            Section(L("Vaults")) {
                ForEach(others) { s in
                    Toggle(isOn: Binding { !model.quiet.contains(s.id) } set: { on in Task { await model.setQuiet(s, !on) } }) { Text(verbatim: s.name) }
                }
                Text(L("What is in a vault that is turned off is not filled in on this Mac, and the search from any app does not find it. The window, vlt and your automatic rules are as before.")).help()
            }
        }
    }
}
