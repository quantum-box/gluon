import GluonCore
import SwiftUI

/// Adds an item, or changes one. Reads no saved secret: what is not touched stays as it is.
struct EditorSheet: View {
    let model: AppModel
    private let item: Item?
    /// Leaves this sheet for the one that makes a key, with the name typed so far.
    private var makeKey: ((String) -> Void)?
    private let start: Draft
    @State private var draft: Draft
    @State private var asking: Asking
    /// One for the life of the sheet, so pressing save again cannot add the item twice.
    @State private var request = UUID()
    @State private var saving = false
    @State private var conflict = false
    @State private var discarding = false
    /// What was put in as the name last. If something else stands there, the owner typed it.
    @State private var siteName: String
    @State private var opened: Set<Part> = []
    @FocusState private var focus: Focus?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.zoom) private var zoom

    private enum Part { case secret, code, notes }
    fileprivate enum Focus: Hashable { case name, secret, code, notes, key, site(UUID), field(UUID) }

    init(model: AppModel, name: String = "", makeKey: ((String) -> Void)? = nil) {
        var draft = Draft()
        draft.title = name
        draft.addresses = [.init()]
        self.init(model, nil, draft)
        self.makeKey = makeKey
    }
    init(model: AppModel, item: Item) { self.init(model, item, Draft(item)) }
    private init(_ model: AppModel, _ item: Item?, _ draft: Draft) {
        (self.model, self.item, start) = (model, item, draft)
        _draft = State(initialValue: draft)
        _asking = State(initialValue: model.newAsking())
        _siteName = State(initialValue: "")
    }

    private var busy: Bool { saving || asking.waiting }
    private var changed: Bool { draft != start }
    /// Nothing but the name would be lost by going to another sheet, and the name goes along.
    private var onlyNamed: Bool {
        var d = draft
        (d.title, d.kind) = (start.title, start.kind)
        return d == start
    }

    var body: some View {
        SheetPage(title: item.map { L("Edit “\($0.shortName)”") } ?? L("New Item"), note: conflict ? "" : draft.isComplete ? L("Nothing changes until you save") : L("Please enter a name"), takesSecrets: true) {
            if let item, let stops = item.stopsByEditing { Problem(L("Saving stops \(item.rules.count) automatic rules"), stops, color: .warn) }
            VStack(alignment: .leading, spacing: 14) {
                if item == nil {
                    EditRow(L("Kind")) { Choices(name: L("Kind"), all: Kind.allCases.map { ($0, $0.name) }, value: $draft.kind) }
                }
                switch draft.kind {
                case .login: sites; name; username; secret
                case .note: name; username; notes; secret; sites
                case .token: name; username; secret; sites
                case .sshKey: name; username; secret; sites
                case .card: name; secret; username
                case .address: name; username
                }
                code
                passkeys
                fields
                if [.card, .address].contains(draft.kind) { sites }
                if draft.kind == .address { secret }
                if draft.kind != .note { notes }
                more
            }
            .disabled(busy)
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { if changed { discarding = true } else { dismiss() } }.keyboardShortcut(.cancelAction).disabled(busy)
            MainButton(L("Save"), key: "⌘S", busy: saving, action: save).keyboardShortcut("s").disabled(!draft.isComplete || conflict || asking.waiting)
        } told: {
            if conflict { Problem(L("Not saved"), L("This item was changed somewhere else first. What you typed is still on this page. It is lost when you press “Cancel”. Write down what you need, and then open the item again.")) }
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
        .interactiveDismissDisabled()
        .onChange(of: draft.addresses.first?.site.url) {
            draft.nameAfterSite(replacing: siteName)
            if let host = draft.addresses.first?.site.link?.host(), draft.title == host { siteName = host }
        }
        .onChange(of: changed) { model.hasUnsaved = changed }
        .onDisappear { model.hasUnsaved = false }
        .sheet(isPresented: $discarding) {
            AskPage(title: L("Discard what you typed?"), text: L("It has not been saved yet."), danger: L("Discard"), safe: L("Keep Editing")) { dismiss() }.guarded()
        }
    }

    private func save() {
        guard draft.isComplete, !conflict, !busy else { return }
        // Only a change of something saved is asked about.
        if let item { Task { await change(item) } } else {
            saving = true
            Task { await add() }
        }
    }
    private func add() async {
        await asking.quietly { [draft, request] in try await model.add(draft.kind, draft.patch, request: request) }
        saving = false
        if asking.outcome == .none { dismiss() }
    }
    private func change(_ item: Item) async {
        await asking(refused: L("Canceled. Nothing was changed")) { [draft] in
            do {
                try await model.edit(item, draft.patch)
                dismiss()
                if !item.rules.isEmpty, draft.patch != Patch() { model.asking.say(L("Saved. \(item.rules.count) automatic rules were stopped. To go on using them, allow them again")) }
            } catch Failure.revisionConflict { conflict = true }
            return nil
        }
    }

    // MARK: Rows

    private var name: some View { EditRow(L("Name")) { Plain(L("Name"), $draft.title).focused($focus, equals: .name) } }

    @ViewBuilder private var username: some View {
        if draft.kind.hasNameOfItsOwn || !draft.username.isEmpty || item?.username.isEmpty == false {
            EditRow(draft.kind.usernameName) {
                VStack(alignment: .leading, spacing: 6) {
                    Plain(draft.kind.usernameName, $draft.username)
                    if draft.lacksUsername { Text(L("The user name is empty. Only the password will be filled in.")).styled(.callout).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
                }
            }
        }
    }

    @ViewBuilder private var sites: some View {
        // The empty one that a new login starts with means nothing for the other kinds.
        ForEach($draft.addresses) { $a in
            if draft.kind == .login || !a.site.url.isEmpty || a.id != start.addresses.first?.id || item != nil {
                EditRow(L("Site")) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Plain(L("Site"), $a.site.url, prompt: "https://example.com").focused($focus, equals: .site(a.id))
                            if draft.addresses.count > 1 || item != nil { IconButton("minus.circle", L("Delete Site")) { draft.addresses.removeAll { $0.id == a.id } } }
                        }
                        if draft.kind == .login { Toggle(L("Use AutoFill on the whole site"), isOn: $a.site.wholeSite).toggleStyle(.checkbox).styled(.callout) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var secret: some View {
        let title = draft.kind.secretName
        if draft.kind.isForSecret || !draft.secret.isEmpty || item?.hasSecret == true {
            EditRow(title) {
                if item?.hasSecret == true, !opened.contains(.secret) || draft.removesSecret {
                    Kept(title: title, removed: draft.removesSecret) { open(.secret, draft.kind == .sshKey ? .key : .secret) } remove: { (draft.removesSecret, draft.secret) = (true, "") } back: { draft.removesSecret = false }
                } else if draft.kind == .sshKey {
                    VStack(alignment: .leading, spacing: 6) {
                        LongText(title, $draft.secret, mono: true).focused($focus, equals: .key)
                        Text(L("Paste the private key. It is in the file whose name does not end in .pub.")).help()
                        if let makeKey, onlyNamed { TextButton(L("Make a New Key for Git Instead…")) { makeKey(draft.title) } }
                    }
                } else {
                    NewSecret(text: $draft.secret, prompt: draft.kind == .login ? L("Site password") : title, makes: draft.kind == .login, model: model, site: draft.addresses.first?.site.link?.host() ?? draft.title, focus: $focus)
                }
            }
        }
    }

    @ViewBuilder private var code: some View {
        if item?.hasCode == true, !opened.contains(.code) || draft.removesCode {
            EditRow(L("Code")) { Kept(title: L("Code"), removed: draft.removesCode) { open(.code, .code) } remove: { (draft.removesCode, draft.oneTimeCode) = (true, "") } back: { draft.removesCode = false } }
        } else if opened.contains(.code) || !draft.oneTimeCode.isEmpty {
            EditRow(L("Code")) { SecretField(prompt: L("Setup key, or otpauth://…"), text: $draft.oneTimeCode, mono: true).focused($focus, equals: .code) }
        }
    }

    @ViewBuilder private var passkeys: some View {
        if let item {
            ForEach(Array(item.passkeys.enumerated()), id: \.offset) { i, k in
                let removed = draft.removedPasskeys.contains(i)
                EditRow(L("Passkey")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Kept(title: L("Passkey"), says: k.spoken, more: L("Delete…"), removed: removed, remove: { draft.removedPasskeys.insert(i) }, back: { draft.removedPasskeys.remove(i) })
                        if removed { Text(verbatim: L("The passkey for \(k.spoken) will be deleted. If you have no other way to sign in, you will lose access to that account")).styled(.callout).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var fields: some View {
        ForEach($draft.fields) { $f in
            if let part = f.part { EditRow(part.label) { known(part, $f) } } else { EditRow(L("Extra Field")) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Plain(L("Name of the field"), $f.name, prompt: L("Name of the field")).focused($focus, equals: .field(f.id))
                        IconButton("minus.circle", L("Delete \(f.name.isEmpty ? L("Extra Field") : f.name)")) { draft.remove(f.id) }
                    }
                    SecretField(prompt: f.saved == nil ? L("Contents") : L("Not changed"), text: $f.value, name: L("Contents of \(f.name.isEmpty ? L("Extra Field") : f.name)"))
                }
            } }
        }
    }
    private func known(_ part: Kind.Part, _ f: Binding<Draft.Field>) -> some View {
        let kept = f.wrappedValue.saved != nil
        return HStack(spacing: 6) {
            if part.hidden { SecretField(prompt: kept ? L("Not changed") : "", text: f.value, name: part.label) } else {
                Plain(part.label, f.value, prompt: kept ? L("Not changed") : part.name == "cc-exp" ? "MM/YY" : "")
            }
            if kept { IconButton("minus.circle", L("Delete \(part.label)")) { draft.remove(f.wrappedValue.id) } }
        }
    }

    @ViewBuilder private var notes: some View {
        if item?.hasNotes == true, draft.notesAreHidden || draft.removesNotes {
            EditRow(L("Notes")) {
                Kept(title: L("Notes"), removed: draft.removesNotes) { showNotes() } remove: { draft.removesNotes = true } back: { draft.removesNotes = false }
            }
        } else if draft.kind == .note || item?.hasNotes == true || opened.contains(.notes) || !draft.notes.isEmpty {
            EditRow(L("Notes")) { LongText(L("Notes"), $draft.notes).focused($focus, equals: .notes) }
        }
    }
    private func showNotes() {
        guard let item else { return }
        Task {
            await asking(refused: L("Canceled. Nothing was shown")) {
                draft.show(notes: try await model.notes(of: item))
                move(.notes)
                return nil
            }
        }
    }

    private var more: some View {
        EditRow("") {
            HStack(spacing: 18) {
                if draft.kind == .login, item?.hasCode != true, !opened.contains(.code) { TextButton(L("+ One-Time Code")) { open(.code, .code) } }
                if draft.kind != .login || draft.addresses.last?.site.url.isEmpty != true { TextButton(L("+ Site")) { addSite() } }
                if draft.kind != .note, item?.hasNotes != true, !opened.contains(.notes) { TextButton(L("+ Notes")) { open(.notes, .notes) } }
                TextButton(L("+ Extra Field")) {
                    let new = Draft.Field()
                    draft.fields.append(new)
                    move(.field(new.id))
                }
            }
        }
    }
    private func addSite() {
        if draft.kind != .login, item == nil, draft.addresses.first?.site.url.isEmpty == true { draft.addresses.removeFirst() }
        let new = Draft.Address()
        draft.addresses.append(new)
        move(.site(new.id))
    }
    private func open(_ part: Part, _ to: Focus) {
        opened.insert(part)
        move(to)
    }
    /// The row is there only after the next drawing.
    private func move(_ to: Focus) { Task { await soon { focus = to } } }
}

/// Label and field. The label is drawn for the eye only; the group carries its name.
struct EditRow<V: View>: View {
    @Environment(\.zoom) private var zoom
    let label: String
    @ViewBuilder var v: V
    init(_ label: String, @ViewBuilder v: () -> V) { (self.label, self.v) = (label, v()) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(Color.soft).frame(width: 92 * zoom, alignment: .trailing).accessibilityHidden(true)
            v.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .contain).accessibilityLabel(label)
        }
    }
}

struct Plain: View {
    let name: String
    @Binding var text: String
    var prompt = ""
    init(_ name: String, _ text: Binding<String>, prompt: String = "") { (self.name, self.prompt) = (name, prompt); _text = text }
    var body: some View {
        TextField(name, text: $text, prompt: Text(verbatim: prompt)).labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large).styled(.body).autocorrectionDisabled()
    }
}

private struct LongText: View {
    @Environment(\.zoom) private var zoom
    let name: String
    @Binding var text: String
    var mono = false
    init(_ name: String, _ text: Binding<String>, mono: Bool = false) { (self.name, self.mono) = (name, mono); _text = text }
    var body: some View {
        TextEditor(text: $text).styled(mono ? .callout : .body, mono: mono).exact().scrollContentBackground(.hidden).frame(height: 92 * zoom).padding(4)
            .background(Color.page, in: .rect(cornerRadius: 6)).overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.rule) }.accessibilityLabel(name)
    }
}

/// Something saved that nobody has read here.
private struct Kept: View {
    let title: String
    var says = L("Not changed")
    var more = L("Delete")
    let removed: Bool
    var change: (() -> Void)?
    let remove: () -> Void
    let back: () -> Void

    init(title: String, says: String? = nil, more: String = L("Delete"), removed: Bool, change: (() -> Void)? = nil, remove: @escaping () -> Void, back: @escaping () -> Void) {
        (self.title, self.says, self.more, self.removed, self.change, self.remove, self.back) = (title, says ?? L("Not changed"), more, removed, change, remove, back)
    }
    var body: some View {
        HStack(spacing: 16) {
            if removed {
                Label(L("Deleted when you save"), systemImage: "trash").foregroundStyle(Color.bad)
                Spacer(minLength: 0)
                TextButton(L("Undo"), action: back).accessibilityLabel(L("Do not delete \(title)"))
            } else {
                Text(verbatim: says).foregroundStyle(change == nil ? Color.primary : .soft).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let change { TextButton(L("Change…"), action: change).accessibilityLabel(L("Change \(title)")) }
                TextButton(more, action: remove).accessibilityLabel(L("Delete \(title)"))
            }
        }
    }
}

/// Makes a password only when asked: the site may already know another one.
private struct NewSecret: View {
    @Environment(\.zoom) private var zoom
    @Binding var text: String
    let prompt: String
    let makes: Bool
    let model: AppModel
    let site: String
    let focus: FocusState<EditorSheet.Focus?>.Binding
    @State private var made: String?
    @State private var visible = false
    @State private var length = 20.0
    @State private var symbols = true
    @State private var words = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SecretField(prompt: prompt, text: $text, mono: made != nil, shown: $visible).focused(focus, equals: .secret)
                if makes { SideButton(made == nil ? L("Make a New One") : L("Another One"), action: make).fixedSize() }
            }
            if made != nil {
                Choices(name: L("Kind of Password"), all: [(false, L("Characters")), (true, L("Words"))], value: $words)
                if words { Text(L("Six words are easier to read and to type.")).help() } else { HStack(spacing: 10) {
                    Text(L("Length"))
                    Slider(value: $length, in: 12...40) { Text(L("Length")) }.labelsHidden().accessibilityValue(L("\(Int(length)) characters")).tint(.fill).frame(width: 120)
                    Text(L("\(Int(length)) characters")).monospacedDigit()
                    Spacer(minLength: 0)
                    Toggle(L("Use symbols"), isOn: $symbols).toggleStyle(.checkbox)
                }
                .styled(.callout) }
                Text(L("You do not need to remember it. Change the password at the site to this one too.")).help()
            }
        }
        .onChange(of: Int(length)) { make() }
        .onChange(of: symbols) { make() }
        .onChange(of: words) { make() }
        // It may be copied from here and never saved. Not each one on the way to the right length.
        .task(id: made) {
            guard let made, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            await model.keepMade(made, site: site)
        }
        .onChange(of: text) { if text != made { made = nil } } // the owner's own now
    }
    private func make() {
        guard words else { return take(randomPassword(length: Int(length), symbols: symbols)) }
        Task { if let all = try? await model.suggestWords(), words { take(all.joined(separator: "-")) } }
    }
    private func take(_ new: String) { (made, text, visible) = (new, new, true) }
}
