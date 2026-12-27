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
        SheetPage(title: item.map { "「\($0.shortName)」を編集" } ?? "新しい項目", note: conflict ? "" : draft.isComplete ? "保存するまで、何も変わりません" : "名前を入れてください", takesSecrets: true) {
            if let item, let stops = item.stopsByEditing { Problem("保存すると、自動で使うルール\(item.rules.count)件が止まります", stops, color: .warn) }
            VStack(alignment: .leading, spacing: 14) {
                if item == nil {
                    EditRow("種類") { Segments(name: "種類", all: Kind.allCases.map { ($0, $0.name) }, value: $draft.kind) }
                }
                switch draft.kind {
                case .login: sites; name; username; secret
                case .note: name; username; notes; secret; sites
                case .token: name; username; secret; sites
                case .sshKey: name; username; secret; sites
                }
                code
                passkeys
                fields
                if draft.kind != .note { notes }
                more
            }
            .disabled(busy)
        } buttons: {
            SideButton("やめる", key: "esc") { if changed { discarding = true } else { dismiss() } }.keyboardShortcut(.cancelAction).disabled(busy)
            MainButton("保存", key: "⌘S", busy: saving, action: save).keyboardShortcut("s").disabled(!draft.isComplete || conflict || asking.waiting)
        } told: {
            if conflict { Problem("保存していません", "この項目は、ほかの場所で先に変更されました。入力した内容は、まだこの画面にあります。「やめる」を押すと消えます。要るものを控えてから、項目を開き直してください。") }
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
            AskPage(title: "入力した内容を捨てますか？", text: "まだ保存していません。", danger: "捨てる", safe: "編集に戻る") { dismiss() }.guarded()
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
        await asking(refused: "取り消しました。何も変えていません") { [draft] in
            do {
                try await model.edit(item, draft.patch)
                dismiss()
                if !item.rules.isEmpty, draft.patch != Patch() { model.asking.say("保存しました。自動で使うルール\(item.rules.count)件が止まりました。続けて使うなら、もう一度許してください") }
            } catch Failure.revisionConflict { conflict = true }
            return nil
        }
    }

    // MARK: Rows

    private var name: some View { EditRow("名前") { Plain("名前", $draft.title).focused($focus, equals: .name) } }

    @ViewBuilder private var username: some View {
        if draft.kind == .login || draft.kind == .sshKey || !draft.username.isEmpty || item?.username.isEmpty == false {
            EditRow("ユーザー名") { Plain("ユーザー名", $draft.username) }
        }
    }

    @ViewBuilder private var sites: some View {
        // The empty one that a new login starts with means nothing for the other kinds.
        ForEach($draft.addresses) { $a in
            if draft.kind == .login || !a.site.url.isEmpty || a.id != start.addresses.first?.id || item != nil {
                EditRow("サイト") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Plain("サイト", $a.site.url, prompt: "https://example.com").focused($focus, equals: .site(a.id))
                            if draft.addresses.count > 1 || item != nil { IconButton("minus.circle", "サイトを消す") { draft.addresses.removeAll { $0.id == a.id } } }
                        }
                        if draft.kind == .login { Toggle("自動入力を、同じサイト全体で使う", isOn: $a.site.wholeSite).toggleStyle(.checkbox).styled(.callout) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var secret: some View {
        let title = draft.kind.secretName
        if draft.kind != .note || !draft.secret.isEmpty || item?.hasSecret == true {
            EditRow(title) {
                if item?.hasSecret == true, !opened.contains(.secret) || draft.removesSecret {
                    Kept(title: title, removed: draft.removesSecret) { open(.secret, draft.kind == .sshKey ? .key : .secret) } remove: { (draft.removesSecret, draft.secret) = (true, "") } back: { draft.removesSecret = false }
                } else if draft.kind == .sshKey {
                    VStack(alignment: .leading, spacing: 6) {
                        LongText(title, $draft.secret, mono: true).focused($focus, equals: .key)
                        Text("秘密の方の鍵を貼り付けます。ファイルの名前の最後に .pub が付かない方です。").help()
                        if let makeKey, onlyNamed { TextButton("貼り付けずに、Git用の鍵を新しく作る…") { makeKey(draft.title) } }
                    }
                } else {
                    NewSecret(text: $draft.secret, prompt: draft.kind == .login ? "サイトで使うパスワード" : title, makes: draft.kind == .login, focus: $focus)
                }
            }
        }
    }

    @ViewBuilder private var code: some View {
        if item?.hasCode == true, !opened.contains(.code) || draft.removesCode {
            EditRow("コード") { Kept(title: "コード", removed: draft.removesCode) { open(.code, .code) } remove: { (draft.removesCode, draft.oneTimeCode) = (true, "") } back: { draft.removesCode = false } }
        } else if opened.contains(.code) || !draft.oneTimeCode.isEmpty {
            EditRow("コード") { SecretField(prompt: "設定キー、またはotpauth://…", text: $draft.oneTimeCode, mono: true).focused($focus, equals: .code) }
        }
    }

    @ViewBuilder private var passkeys: some View {
        if let item {
            ForEach(Array(item.passkeys.enumerated()), id: \.offset) { i, k in
                let removed = draft.removedPasskeys.contains(i)
                EditRow("パスキー") {
                    VStack(alignment: .leading, spacing: 4) {
                        Kept(title: "パスキー", says: k.spoken, more: "消す…", removed: removed, remove: { draft.removedPasskeys.insert(i) }, back: { draft.removedPasskeys.remove(i) })
                        if removed { Text(verbatim: "\(k.spoken)のパスキーが消えます。ほかに入る方法がなければ、アカウントに入れなくなります").styled(.callout).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var fields: some View {
        ForEach($draft.fields) { $f in
            EditRow("ほかの欄") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Plain("欄の名前", $f.name, prompt: "欄の名前").focused($focus, equals: .field(f.id))
                        IconButton("minus.circle", "\(f.name.isEmpty ? "ほかの欄" : f.name)を消す") { draft.fields.removeAll { $0.id == f.id } }
                    }
                    SecretField(prompt: f.saved == nil ? "中身" : "変えません", text: $f.value, name: "\(f.name.isEmpty ? "ほかの欄" : f.name)の中身")
                }
            }
        }
    }

    @ViewBuilder private var notes: some View {
        if item?.hasNotes == true, draft.notesAreHidden || draft.removesNotes {
            EditRow("メモ") {
                Kept(title: "メモ", removed: draft.removesNotes) { showNotes() } remove: { draft.removesNotes = true } back: { draft.removesNotes = false }
            }
        } else if draft.kind == .note || item?.hasNotes == true || opened.contains(.notes) || !draft.notes.isEmpty {
            EditRow("メモ") { LongText("メモ", $draft.notes).focused($focus, equals: .notes) }
        }
    }
    private func showNotes() {
        guard let item else { return }
        Task {
            await asking(refused: "取り消しました。何も表示していません") {
                draft.show(notes: try await model.notes(of: item))
                move(.notes)
                return nil
            }
        }
    }

    private var more: some View {
        EditRow("") {
            HStack(spacing: 18) {
                if draft.kind == .login, item?.hasCode != true, !opened.contains(.code) { TextButton("＋ ワンタイムコード") { open(.code, .code) } }
                if draft.kind != .login || draft.addresses.last?.site.url.isEmpty != true { TextButton("＋ サイト") { addSite() } }
                if draft.kind != .note, item?.hasNotes != true, !opened.contains(.notes) { TextButton("＋ メモ") { open(.notes, .notes) } }
                TextButton("＋ ほかの欄") {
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
    var says = "変えません"
    var more = "消す"
    let removed: Bool
    var change: (() -> Void)?
    let remove: () -> Void
    let back: () -> Void

    init(title: String, says: String? = nil, more: String = "消す", removed: Bool, change: (() -> Void)? = nil, remove: @escaping () -> Void, back: @escaping () -> Void) {
        (self.title, self.says, self.more, self.removed, self.change, self.remove, self.back) = (title, says ?? "変えません", more, removed, change, remove, back)
    }
    var body: some View {
        HStack(spacing: 16) {
            if removed {
                Label("保存すると消えます", systemImage: "trash").foregroundStyle(Color.bad)
                Spacer(minLength: 0)
                TextButton("元に戻す", action: back).accessibilityLabel("\(title)を消すのをやめる")
            } else {
                Text(verbatim: says).foregroundStyle(change == nil ? Color.primary : .soft).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let change { TextButton("変える…", action: change).accessibilityLabel("\(title)を変える") }
                TextButton(more, action: remove).accessibilityLabel("\(title)を消す")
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
    let focus: FocusState<EditorSheet.Focus?>.Binding
    @State private var made: String?
    @State private var visible = false
    @State private var length = 20.0
    @State private var symbols = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SecretField(prompt: prompt, text: $text, mono: made != nil, shown: $visible).focused(focus, equals: .secret)
                if makes { SideButton(made == nil ? "新しく作る" : "別の案", action: make).fixedSize() }
            }
            if made != nil {
                HStack(spacing: 10) {
                    Text("長さ")
                    Slider(value: $length, in: 12...40) { Text("長さ") }.labelsHidden().accessibilityValue("\(Int(length))文字").tint(.fill).frame(width: 120)
                    Text("\(Int(length))文字").monospacedDigit()
                    Spacer(minLength: 0)
                    Toggle("記号を入れる", isOn: $symbols).toggleStyle(.checkbox)
                }
                .styled(.callout)
                Text("覚えなくて大丈夫です。サイトの方も、このパスワードにしてください。").help()
            }
        }
        .onChange(of: Int(length)) { make() }
        .onChange(of: symbols) { make() }
        .onChange(of: text) { if text != made { made = nil } } // the owner's own now
    }
    private func make() {
        let new = randomPassword(length: Int(length), symbols: symbols)
        (made, text, visible) = (new, new, true)
    }
}
