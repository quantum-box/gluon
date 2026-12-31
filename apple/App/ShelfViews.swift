import GluonCore
import SwiftUI

/// Which items the list shows. In the place of a sidebar, which would take a third column.
struct FilterMenu: View {
    @Bindable var model: AppModel

    var body: some View {
        let live = model.items.filter { !$0.shelf.archived }
        let kinds = Kind.allCases.filter { k in live.contains { $0.kind == k && !$0.damaged } }
        let attention = live.count(where: model.needsAttention)
        Menu {
            Picker(L("Show"), selection: $model.filter) {
                row(.all, "tray.full")
                row(.favorites, "star")
                if attention > 0 || model.filter == .attention { Label(L("Needs Attention (\(attention))"), systemImage: "exclamationmark.shield").tag(Filter.attention) }
                Divider()
                ForEach(kinds) { row(.kind($0), nil) }
                if !model.tags.isEmpty {
                    Divider()
                    ForEach(model.tags, id: \.self) { row(.tag($0), "tag") }
                }
                Divider()
                row(.archive, "archivebox")
            }
            .pickerStyle(.inline).labelsHidden()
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

    @ViewBuilder private func row(_ f: Filter, _ symbol: String?) -> some View {
        if let symbol { Label(f.name, systemImage: symbol).tag(f) } else { Text(verbatim: f.name).tag(f) }
    }
}

/// What could be better about the item, and what to do.
struct AdviceLines: View {
    let model: AppModel
    let item: Item

    var body: some View {
        let all = advice
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(all, id: \.self) { text in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.shield").foregroundStyle(Color.warn).accessibilityHidden(true)
                        Text(verbatim: text).styled(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.vertical, 12).accessibilityElement(children: .contain)
        }
    }
    private var advice: [String] {
        guard !item.shelf.archived else { return [] }
        let r = model.reviews[item.id] ?? Review()
        return (r.isWeak ? [L("This password is easy to guess. Make a new one at the site, and save it here.")] : [])
            + (r.others > 0 ? [L("The same password is in \(r.others) other items. If one site leaks it, the others are open too.")] : [])
            + (item.openSite == nil ? [] : [L("The saved site is not encrypted (http). If the site has an https address, save that one.")])
            + item.rules.filter { $0.isEnding() }.map(ending)
    }
    private func ending(_ r: Rule) -> String {
        guard let left = r.daysLeft(), left > 0 else { return L("The rule “\(r.shortName)” has ended. Renew it below if you still need it, or stop it.") }
        return L("The rule “\(r.shortName)” works for \(left) more days. Renew it below if you still need it.")
    }
}

/// The passwords from before, for a site that did not take the new one.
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
                    Text(L("Earlier Passwords (\(item.shelf.earlier.count))"))
                }
                .foregroundStyle(Color.soft).contentShape(.rect)
            }
            .buttonStyle(.plain).padding(.vertical, 10).accessibilityValue(open ? L("Open") : L("Closed"))
            if open {
                Hairline()
                ForEach(Array(item.shelf.earlier.enumerated()), id: \.offset) { i, until in
                    let part = SecretPart.earlier(i), shown = model.revealed[part]
                    FieldRow(L("Until \(until.formatted(date: .abbreviated, time: .omitted))")) {
                        if let shown { Stored(shown, mono: true) } else { Hidden(name: L("Earlier Password")) }
                    } action: {
                        IconButton(shown == nil ? "eye" : "eye.slash", shown == nil ? L("Show Earlier Password") : L("Hide Earlier Password")) { desk.show(part) }
                        IconButton("doc.on.doc", L("Copy Earlier Password")) { desk.copy(part) }
                    }
                }
                TextButton(L("Delete the Earlier Passwords…")) { desk.forgetEarlier() }.disabled(!desk.canSave).padding(.vertical, 10)
            }
        }
    }
}

/// Chooses among the tags in use, or makes a new one.
struct TagSheet: View {
    let model: AppModel
    let item: Item
    @State private var chosen: [String]
    @State private var all: [String]
    @State private var new = ""
    @State private var asking: Asking
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, item: Item) {
        (self.model, self.item) = (model, item)
        _chosen = State(initialValue: item.shelf.tags)
        _all = State(initialValue: model.tags + item.shelf.tags.filter { !model.tags.contains($0) })
        _asking = State(initialValue: model.newAsking())
    }

    private var typed: String { new.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// What the vault takes: no line break or the like, and not too long.
    private var usable: Bool { !typed.isBlank && typed.visible == typed && typed.unicodeScalars.count <= Shelf.longestTag }
    private var result: [String] { usable && !chosen.contains(typed) ? chosen + [typed] : chosen }
    private var ready: Bool { (typed.isEmpty || usable) && result.count <= Shelf.mostTags && !saving }

    var body: some View {
        SheetPage(title: L("Tags of “\(item.shortName)”"), width: 420) {
            if !all.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(all, id: \.self) { t in
                        Toggle(isOn: Binding { chosen.contains(t) } set: { on in chosen = chosen.filter { $0 != t } + (on ? [t] : []) }) { Text(verbatim: t.visible) }.toggleStyle(.checkbox)
                    }
                }
            }
            HStack(spacing: 8) {
                Plain(L("New Tag"), $new, prompt: L("New Tag"))
                SideButton(L("Add")) { add() }.fixedSize().disabled(!usable)
            }
            if !typed.isEmpty, !usable { Text(L("A tag can have up to \(Shelf.longestTag) characters")).help() }
            if result.count > Shelf.mostTags { Text(L("An item can have up to \(Shelf.mostTags) tags")).help() }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            MainButton(L("Save"), key: "↩", busy: saving) { save() }.keyboardShortcut(.defaultAction).disabled(!ready)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
    }

    private func add() {
        guard usable else { return }
        if !all.contains(typed) { all.append(typed) }
        (chosen, new) = (result, "")
    }
    private func save() {
        guard ready else { return }
        var shelf = item.shelf
        shelf.tags = result
        guard shelf != item.shelf else { return dismiss() }
        saving = true
        Task {
            let done = await asking.quietly { [shelf] in try await model.arrange(item, shelf) }
            saving = false
            if done { dismiss() }
        }
    }
}
