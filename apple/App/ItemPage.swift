import GluonCore
import SwiftUI

/// One item: its name, what to do with it, what became of that, and everything it holds.
struct ItemPage: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let model: AppModel
    let desk: Desk
    let item: Item

    private var waiting: Bool { model.asking.waiting }
    /// Whether the line under the buttons is in view. What was asked for further down is told there too.
    @State private var told = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: item.symbol).styled(.heading).foregroundStyle(Color.soft).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.name).styled(.title, .semibold).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                            .help(Text(verbatim: item.name)).accessibilityAddTraits(.isHeader)
                        Text(item.onlyPasskey ? L("Login (only a passkey)") : item.kind.name).foregroundStyle(Color.soft)
                        // Nothing to tell apart while there is only one.
                        if model.spaces.count > 1, let space = model.space(of: item) {
                            Label { Text(verbatim: space.name).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "square.stack") }
                                .styled(.callout).foregroundStyle(Color.soft).accessibilityElement(children: .ignore)
                                .accessibilityLabel(L("Vault: \(space.name)"))
                        }
                        if !item.shelf.tags.isEmpty {
                            Label { Text(verbatim: item.shelf.tags.map(\.visible).joined(separator: ", ")).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "tag") }
                                .styled(.callout).foregroundStyle(Color.soft).accessibilityElement(children: .ignore)
                                .accessibilityLabel(L("Tags: \(item.shelf.tags.map(\.visible).listed)"))
                        }
                    }
                    Spacer(minLength: 0)
                    IconButton(item.shelf.favorite ? "star.fill" : "star", item.shelf.favorite ? L("Remove from Favorites") : L("Add to Favorites")) { desk.toggleFavorite() }.disabled(!desk.canSave)
                }
                if let left = item.daysLeftInTrash() {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(L("In the trash. It is not filled in, and it is deleted for good in \(left) days.")).help()
                        TextButton(L("Put Back")) { desk.putBack() }.disabled(!desk.canChange)
                    }.padding(.top, 10)
                } else if item.shelf.archived {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(L("In the archive. It is not filled in, and no program gets it.")).help()
                        TextButton(L("Take Out of the Archive")) { desk.toggleArchive() }.disabled(!desk.canSave)
                    }.padding(.top, 10)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { buttons }.fixedSize()
                    VStack(alignment: .leading, spacing: 8) { buttons }
                }
                .padding(.top, 16).disabled(waiting).animation(still ? nil : .easeInOut(duration: 0.15), value: model.main)
                OutcomeLine(outcome: model.asking.outcome) { model.asking.stop() }.accessibilityHidden(!told)
                    .onGeometryChange(for: Bool.self) { g in
                        g.bounds(of: .scrollView).map { $0.minY <= 8 && $0.maxY >= g.size.height - 8 } ?? true
                    } action: { told = $0 }
                AdviceLines(model: model, item: item)
                VStack(spacing: 0) { rows }.disabled(waiting)
                FilesSection(model: model, desk: desk, item: item).disabled(waiting)
                if item.shelf.hasEarlier { EarlierSection(model: model, desk: desk, item: item).disabled(waiting) }
                if model.sync?.situation == .on, item.shelf.trashed == nil { ShareSection(model: model, desk: desk, item: item).disabled(waiting) }
                // The vault refuses it for what came from someone else, unless they allow it.
                if !model.sharing.barred.contains(item.id), item.shelf.trashed == nil { UseSection(model: model, desk: desk, item: item).disabled(waiting) }
                if let dates = item.dates { Text(verbatim: dates).help().padding(.top, 14) }
            }
            .padding(24).frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !told, model.asking.outcome != .none {
                VStack(spacing: 0) {
                    Hairline()
                    OutcomeLine(outcome: model.asking.outcome, again: true) { model.asking.stop() }
                        .padding(.horizontal, 24).padding(.vertical, 4).frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
                }.background(Color.page)
            }
        }
    }

    // MARK: Buttons

    /// The filled one is what Return does. That comes from the model, and so does what the other one is.
    @ViewBuilder private var buttons: some View {
        switch model.main {
        case .copyCode:
            MainButton(L("Copy Code"), "clock", key: "↩") { desk.doMain() }
            if item.hasSecret { SideButton(L("Copy \(item.kind.secretName)"), copySymbol, key: "⇧⌘C") { desk.copyMainSecret() } }
        case .show(let part):
            MainButton(L("Show \(item.name(of: part))"), "eye", key: "↩") { desk.doMain() }
            SideButton(L("Copy \(item.name(of: part))"), "doc.on.doc", key: "⇧⌘C") { desk.copy(part) }
        case .copyPublicKey:
            MainButton(L("Copy Public Key"), "doc.on.doc", key: "↩") { desk.doMain() }
            if item.hasSecret { SideButton(L("Copy \(item.kind.secretName)"), key: "⇧⌘C") { desk.copyMainSecret() } }
        case .copy(.notes):
            MainButton(L("Copy Notes"), "doc.on.doc", key: "↩") { desk.doMain() }
            SideButton(L("Hide"), "eye.slash", key: "⌘R") { desk.toggleMainSecret() }
        case .copy(let part):
            MainButton(L("Copy \(item.name(of: part))"), copySymbol, key: "↩") { desk.doMain() }
            if item.hasCode { SideButton(L("Copy Code"), "clock", key: "⌥⌘C") { desk.copyCode() } }
        case nil:
            if item.onlyPasskey { Text(L("There is nothing to copy. A passkey is a key that cannot be taken out.")).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
        }
    }
    private var copySymbol: String { item.kind == .login ? "key" : "doc.on.doc" }

    // MARK: Rows

    private enum Row: Hashable {
        case username, publicKey, secret, code, site(Int), passkey(Int), field(Int), notes
    }
    /// What the item does not have is left out.
    private var all: [Row] {
        let name: [Row] = item.username.isEmpty ? [] : [.username], secret: [Row] = item.hasSecret ? [.secret] : []
        return ([.login, .address].contains(item.kind) ? name + secret : (item.publicKey == nil ? [] : [.publicKey]) + secret + name) + (item.hasCode ? [.code] : [])
            + item.sites.indices.map(Row.site) + item.passkeys.indices.map(Row.passkey) + item.fields.indices.map(Row.field)
            + (item.hasNotes && item.kind != .note ? [.notes] : [])
    }

    @ViewBuilder private var rows: some View {
        if item.kind == .note, item.hasNotes {
            Hairline()
            Group {
                if let text = model.revealed[.notes] { Text(verbatim: text).lineSpacing(6).textSelection(.enabled) } else { Text(L("The notes are hidden")).foregroundStyle(Color.soft) }
            }
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14)
            if !all.isEmpty { Hairline() }
        }
        ForEach(all, id: \.self) { row($0, last: $0 == all.last) }
        if let twins = item.twinsNote(among: model.items) { Text(verbatim: twins).help().frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10) }
    }

    @ViewBuilder private func row(_ r: Row, last: Bool) -> some View {
        switch r {
        case .username:
            FieldRow(item.kind.usernameName, last: last) { Stored(item.username.visible) } action: { IconButton("doc.on.doc", L("Copy \(item.kind.usernameName) (⇧⌘U)")) { desk.copyUsername() } }
        case .publicKey:
            FieldRow(L("Public Key"), last: last) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.publicKey ?? "").styled(.callout, mono: true).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text(L("This one may be seen by others. You register it at GitHub and similar sites.")).help()
                }
            }
        case .secret:
            FieldRow(item.kind.secretName, last: last) {
                VStack(alignment: .leading, spacing: 3) {
                    value(.secret)
                    if item.kind == .sshKey { Text(item.whoHoldsTheKey).help() }
                }
            } action: { eye(.secret, key: "⌘R"); if item.kind != .sshKey { large(.secret) } }
        case .code: CodeRow(model: model, desk: desk, last: last)
        case .site(let i):
            let site = item.sites[i], parts = site.parts
            FieldRow(L("Site"), last: last) { SiteText(host: parts.host, path: parts.path, whole: item.kind == .login ? site.wholeSite : nil) } action: {
                if site.link != nil { IconButton("arrow.up.right", i == 0 ? L("Open Site (⌘O)") : L("Open Site")) { desk.open(site) } }
            }
        case .passkey(let i):
            let k = item.passkeys[i]
            FieldRow(L("Passkey"), last: last) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: k.site.visible).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: k.user.isBlank ? L("No user name") : L("User name: \(k.user.visible)")).fixedSize(horizontal: false, vertical: true)
                    Text(L("Works for signing in with Safari. It has not been tried with Chrome yet.")).help()
                }.accessibilityElement(children: .combine)
            }
        case .field(let i):
            // The list says only that it is there, also when it needs no hiding.
            FieldRow(item.name(of: .field(i)), last: last) { value(.field(i)) } action: { eye(.field(i)); copy(.field(i)) }
        case .notes:
            FieldRow(L("Notes"), last: last) { value(.notes) } action: { eye(.notes); copy(.notes) }
        }
    }

    @ViewBuilder private func value(_ part: SecretPart) -> some View {
        if let text = model.revealed[part] { Stored(text, mono: part != .notes) } else { Hidden(name: item.name(of: part)) }
    }
    private func eye(_ part: SecretPart, key: String = "") -> some View {
        let shown = model.revealed[part] != nil
        let name = item.name(of: part), does = shown ? L("Hide \(name)") : L("Show \(name)")
        return IconButton(shown ? "eye.slash" : "eye", key.isEmpty ? does : L("\(does) (\(key))")) { desk.show(part) }
    }
    private func large(_ part: SecretPart) -> some View { IconButton("textformat.size.larger", L("Show \(item.name(of: part)) in Large Type")) { desk.enlarge(part) } }
    private func copy(_ part: SecretPart) -> some View { IconButton("doc.on.doc", L("Copy \(item.name(of: part))")) { desk.copy(part) } }
}

/// Only this row is drawn again every second.
private struct CodeRow: View {
    let model: AppModel
    let desk: Desk
    let last: Bool

    var body: some View {
        FieldRow(L("Code"), last: last) {
            if let code = model.code {
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    let left = Int(code.until.timeIntervalSince(t.date).rounded(.up))
                    if left > 0 { CodeText(code: code.text, left: left, period: left > 30 ? 60 : 30) } else { Hidden(name: L("One-Time Code")) }
                }
            } else { Hidden(name: L("One-Time Code")) }
        } action: {
            IconButton(model.code == nil ? "eye" : "eye.slash", model.code == nil ? L("Show Code") : L("Hide Code")) { desk.showCode() }
        }
    }
}

struct DamagedPage: View {
    let model: AppModel
    let desk: Desk

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.warn)
                    Text(L("This item cannot be read"))
                }
                .styled(.title, .semibold).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                Facts([
                    (L("What happened"), L("It was altered, or it is damaged. It is not known which item it was.")),
                    (L("State now"), L("Your other items work. While this item is there, no new backup can be made and the keys cannot be replaced.")),
                    (L("What to do next"), L("After you delete this item, you can make backups and replace the keys again. An earlier backup may still have it, but restoring that takes your other items back to that time too.")),
                ])
                VStack(alignment: .leading, spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { buttons }.fixedSize()
                        VStack(alignment: .leading, spacing: 8) { buttons }
                    }
                    .disabled(model.asking.waiting)
                    OutcomeLine(outcome: model.asking.outcome) { model.asking.stop() }
                }
            }
            .padding(24).frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    @ViewBuilder private var buttons: some View {
        MainButton(L("Check a Backup…")) { desk.sheet = .verify }
        SideButton(L("Delete This Item…"), danger: true) { desk.delete() }.disabled(!desk.canSave)
    }
}
