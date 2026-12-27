import GluonCore
import SwiftUI

/// A new rule, or a changed one. The agent shows all of it again before it counts.
struct RuleSheet: View {
    let model: AppModel
    let item: Item
    private let start: RuleDraft
    @State private var draft: RuleDraft
    @State private var asking: Asking
    /// What was left already, or shown by an attempt to save. Nobody is told of a slip while still typing.
    @State private var told: Set<RuleDraft.Field> = []
    @State private var refused: [RuleDraft.Field: String] = [:]
    @State private var conflict = false
    @State private var discarding = false
    @State private var more: Bool
    /// The field to bring into view. Counted, so that the same one can be asked for again.
    @State private var place: Place?
    private struct Place: Equatable { let field: RuleDraft.Field, count: Int }
    @FocusState private var focus: RuleDraft.Field?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.zoom) private var zoom

    init(model: AppModel, item: Item, rule: Rule? = nil) {
        let draft = RuleDraft(for: item, among: model.items, changing: rule)
        (self.model, self.item, start) = (model, item, draft)
        _draft = State(initialValue: draft)
        _asking = State(initialValue: model.newAsking())
        _more = State(initialValue: rule != nil)
    }

    private static let advanced: Set<RuleDraft.Field> = [.auth, .header, .port, .body]
    /// These have nothing to type into.
    private static let chosen: Set<RuleDraft.Field> = [.methods, .auth, .body]
    private var changed: Bool { draft != start }
    private var title: String {
        if let before = draft.before { return "ルール「\(before.shortName)」を変える" }
        return draft.forGit ? "「\(item.shortName)」でGitの署名を許す" : "「\(item.shortName)」のルールを作る"
    }
    private var note: String {
        if conflict { return "" }
        if !draft.isComplete { return "空いている所を入れてください" }
        return draft.fields.contains { problem($0) != nil } ? "赤い所を直してください" : "保存を押すと、確認の画面が出ます"
    }

    var body: some View {
        ScrollViewReader { reader in
            SheetPage(title: title, note: note) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(Rule.anybody + (draft.forGit ? "コミットのほか、タグと署名付きpushにも使えます。リポジトリは選べません。" : Rule.unlimited)).help()
                    row(.name, "名前", draft.forGit ? "" : "AIがコマンドで使う、短い名前です。") { Plain("名前", $draft.name, prompt: draft.forGit ? "" : "例: status").focused($focus, equals: .name) }
                    if !draft.forGit { server }
                    row(.perHour, "回数") {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("1時間に").accessibilityHidden(true)
                            Plain("1時間の回数", $draft.perHour).focused($focus, equals: .perHour).frame(width: 84 * zoom)
                            Text("回まで").accessibilityHidden(true)
                        }
                    }
                    if !draft.forGit { details }
                }
                .disabled(asking.waiting)
            } buttons: {
                SideButton("やめる", key: "esc") { if changed { discarding = true } else { dismiss() } }.keyboardShortcut(.cancelAction).disabled(asking.waiting)
                MainButton("保存", key: "⌘S", action: save).keyboardShortcut("s").disabled(!draft.isComplete || conflict || asking.waiting)
            } told: {
                if conflict { Problem("保存していません", "この項目は、ほかの場所で先に変更されました。「やめる」を押して、項目を見てから、もう一度作ってください。") }
                if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
            }
            .onChange(of: place) { if let place { reader.scrollTo(place.field, anchor: .center) } }
        }
        .interactiveDismissDisabled()
        .onChange(of: focus) { old, _ in
            if let old { draft.tidy(old) }
            guard let old, !draft.isEmpty(old), told.insert(old).inserted, let p = draft.problem(old) else { return }
            announce(p)
        }
        .onChange(of: draft) { refused = [:] }
        .onChange(of: changed) { model.hasUnsaved = changed }
        .onDisappear { model.hasUnsaved = false }
        .task { await soon { focus = .name } }
        .sheet(isPresented: $discarding) {
            AskPage(title: "入力した内容を捨てますか？", text: "まだ保存していません。", danger: "捨てる", safe: "編集に戻る") { dismiss() }.guarded()
        }
    }

    private func save() {
        guard draft.isComplete, !conflict, !asking.waiting else { return }
        guard let rule = draft.rule else {
            told = Set(RuleDraft.Field.allCases)
            if let first = draft.problems.first { show(first, draft.problem(first)) }
            return
        }
        let was = focus
        focus = nil // given up here: on a busy Mac we would hear too late that the disabled field lost it
        Task {
            await asking(refused: "取り消しました。何も変えていません") { [draft] in
                do { try await model.allow(rule, for: item) } catch Failure.revisionConflict {
                    conflict = true
                    return nil
                } catch let f as Failure {
                    guard let at = RuleDraft.field(of: f) else { throw f }
                    refused[at] = f == .alreadyExists ? "同じ名前か、同じ役目のルールがもうあります" : f.message
                    show(at, refused[at])
                    return nil
                }
                dismiss()
                model.asking.say(draft.before == nil ? "ルール「\(rule.shortName)」を許しました。「やめる」を押すか、項目を編集するまで使えます" : "ルール「\(rule.shortName)」を変えました")
                return nil
            }
            await soon { if focus == nil, !conflict { focus = was ?? .name } }
        }
    }
    private func show(_ f: RuleDraft.Field, _ why: String?) {
        if Self.advanced.contains(f) { more = true }
        if let why { announce(why) }
        Task {
            await soon {
                if !Self.chosen.contains(f) { focus = f }
                place = .init(field: f, count: (place?.count ?? 0) + 1)
            }
        }
    }

    // MARK: Rows

    /// What is chosen, not typed, is told at once.
    private func problem(_ f: RuleDraft.Field) -> String? { refused[f] ?? (told.contains(f) || f == .auth || f == .methods ? draft.problem(f) : nil) }

    private func row(_ f: RuleDraft.Field, _ label: String, _ help: String = "", @ViewBuilder _ v: () -> some View) -> some View {
        EditRow(label) {
            VStack(alignment: .leading, spacing: 5) {
                v()
                if let p = problem(f) {
                    Label(p, systemImage: "exclamationmark.triangle").styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true)
                } else if !help.isEmpty { Text(help).help() }
            }
        }
        .id(f)
    }

    private var onlyReads: Bool { draft.methods.isSubset(of: [.get, .head]) }

    @ViewBuilder private var server: some View {
        row(.host, "送り先", "いつもhttpsで送ります。") { Plain("送り先", $draft.host, prompt: "api.example.com").focused($focus, equals: .host) }
        row(.path, "パス", "書いたパスだけです。「/v1/*」と書くと、その下の全部になります。") { Plain("パス", $draft.path, prompt: "/v1/me").focused($focus, equals: .path) }
        row(.methods, "許す操作", onlyReads ? "" : "書き換えや削除も、確認なしで通ります。要るものだけを選んでください。") {
            // Rows, not a lazy grid: that one has no first line for the label to stand beside.
            let all = Rule.Http.Method.allCases, wide = zoom >= 1.4 ? 2 : 3
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(stride(from: 0, to: all.count, by: wide)), id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        ForEach(all[i..<min(i + wide, all.count)], id: \.self) { m in
                            Toggle(isOn: Binding { draft.methods.contains(m) } set: { if $0 { draft.methods.insert(m) } else { draft.methods.remove(m) } }) { Text(m.says).fixedSize() }.toggleStyle(.checkbox)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private var details: some View {
        Fold(title: "詳しい設定", says: "\(how)、ポート\(draft.port)\(onlyReads ? "" : "、本文は\(draft.body == 0 ? "なし" : draft.body.asSize + "まで")")", open: $more) {
            VStack(alignment: .leading, spacing: 14) {
                row(.auth, "秘密の送り方", "APIの説明書にある方法を選びます。") {
                    Picker("秘密の送り方", selection: $draft.how) {
                        Text("Bearerトークン（多くのAPI）").tag(RuleDraft.How.bearer)
                        Text("Basic認証（ユーザー名と一緒に）").tag(RuleDraft.How.basic)
                        Text("決まったヘッダーに入れる").tag(RuleDraft.How.header)
                    }.labelsHidden().controlSize(menu).fixedSize()
                }
                if draft.how == .header { row(.header, "ヘッダー") { Plain("ヘッダー", $draft.header, prompt: "X-Api-Key").focused($focus, equals: .header) } }
                row(.port, "ポート") { Plain("ポート", $draft.port).focused($focus, equals: .port).frame(width: 84 * zoom) }
                row(.body, "本文の上限", onlyReads ? "GETとHEADには、本文を付けられません。" : "") {
                    Picker("本文の上限", selection: $draft.body) { ForEach(sizes, id: \.self) { Text($0 == 0 ? "本文なし" : $0.asSize).tag($0) } }.labelsHidden().controlSize(menu).fixedSize()
                }
            }
        }
    }
    /// A menu has only the sizes of the system.
    private var menu: ControlSize { zoom >= 1.4 ? .extraLarge : zoom > 1 ? .large : .regular }
    private var how: String { switch draft.how { case .bearer: "Bearerトークン"; case .basic: "Basic認証"; case .header: "ヘッダー" } }
    private var sizes: [Int] { Set([0, 16, 64, 256, 1024].map { $0 * 1024 } + [start.body]).sorted() }
}

private extension Rule.Http.Method {
    var says: String {
        switch self {
        case .get: "GET（読む）"
        case .head: "HEAD（見出し）"
        case .post: "POST（送る）"
        case .put: "PUT（置き換え）"
        case .patch: "PATCH（変更）"
        case .delete: "DELETE（削除）"
        }
    }
}

/// Makes a key inside the agent. Asks nothing, like adding any other item.
struct MakeKeySheet: View {
    let model: AppModel
    @State private var title: String
    @State private var asking: Asking
    @State private var making = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, name: String = "") {
        self.model = model
        _title = State(initialValue: name.isBlank ? "Git署名用の鍵" : name)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: "Git用のSSH鍵を作る", width: 520, note: title.isBlank ? "名前を入れてください" : "") {
            Text("コミットに「この鍵の持ち主が作った」という印を付けるための鍵です。鍵はGluonの中で作り、秘密の方は、暗号化した保管庫にだけ残します。").fixedSize(horizontal: false, vertical: true)
            EditRow("名前") { Plain("名前", $title).focused($focused).disabled(making) }
            Text("作っただけでは、まだ使えません。次の画面で、署名を許します。サーバーへのログインには使えません。").help()
        } buttons: {
            SideButton("やめる", key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(making)
            MainButton("鍵を作る", key: "↩", busy: making, action: make).keyboardShortcut(.defaultAction).disabled(title.isBlank)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
        .interactiveDismissDisabled(making)
        .task { await soon { focused = true } }
    }
    private func make() {
        guard !making, !title.isBlank else { return }
        making = true
        Task {
            await asking.quietly { [title] in try await model.makeSSHKey(title: title.trimmingCharacters(in: .whitespacesAndNewlines)) }
            making = false
            guard asking.outcome == .none else { return }
            dismiss()
            model.asking.say("鍵を作りました。次に、下の「Gitの署名を許す…」を押します")
        }
    }
}

/// What the owner does alone. Gluon never writes to the settings of git.
struct GitSheet: View {
    let model: AppModel
    let item: Item
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: "Gitで署名できるようにする") {
            Text("Gluonは、Gitの設定を書き換えません。写して、ターミナルで自分で実行してください。普段のSSHの設定は変わりません。").fixedSize(horizontal: false, vertical: true)
            if item.rules.isEmpty { Problem("まだ署名を許していません", "この画面を閉じて「Gitの署名を許す…」を押すまで、署名は断られます。", color: .warn) }
            NumberedStep(1, "署名をGluonに頼む、小さなプログラムを置く", "このMacで1回だけです。") { CommandBox("1つ目のコマンド", Setup.gitProgram, model) }
            if let key = item.publicKey {
                NumberedStep(2, "署名したいリポジトリのフォルダで実行する", "まず1つで試します。そのリポジトリだけが変わります。") { CommandBox("2つ目のコマンド", Setup.git(publicKey: key), model) }
                NumberedStep(3, "GitHubに、公開鍵を登録する", "GitHubの設定の「SSH and GPG keys」で、種類を「Signing Key」にして貼り付けます。人に見せてよい鍵です。") { CommandBox("公開鍵", key, model) }
            }
            Text("やめるときは、そのリポジトリで git config --unset commit.gpgsign を実行します。").help()
        } buttons: { MainButton("閉じる", key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        .closedByEscape { dismiss() }
    }
}

struct TerminalSheet: View {
    let model: AppModel
    var helpers = Bundle.main.bundleURL.appending(path: "Contents/Helpers").path
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: "vltを使えるようにする") {
            Text("vltは、ターミナルやAIからGluonに頼むためのコマンドです。アプリの中に入っていて、保管庫も鍵も持ちません。").fixedSize(horizontal: false, vertical: true)
            if let path = Setup.path(helpers: helpers) {
                NumberedStep(1, "vltの場所を、ターミナルに教える", "Gluonは設定を書き換えません。どちらかを写して、自分で1回だけ実行してください。変えたことがなければ、zshの方です。") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("zsh").styled(.callout)
                        CommandBox("zsh用のコマンド", path.zsh, model)
                        Text("fish").styled(.callout).padding(.top, 4)
                        CommandBox("fish用のコマンド", path.fish, model)
                    }
                }
                NumberedStep(2, "ターミナルを開き直して、試す", "使い方が出れば、できています。") { CommandBox("試すコマンド", "vlt", model) }
            } else { Problem("今の場所では使えません", "Gluonを「アプリケーション」フォルダに移してから、もう一度開いてください。") }
            Facts([
                ("vlt http", "ルールの範囲で、秘密を付けて送ります。AIは秘密を見ません。項目の画面でルールを作り、出てきたコマンドを渡します。"),
                ("vlt read", "秘密を文字で出します。毎回確認しますが、頼んだプログラムには見えます。AIには、できるだけ vlt http を使わせてください。"),
            ])
        } buttons: { MainButton("閉じる", key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        .closedByEscape { dismiss() }
    }
}

private extension View {
    func closedByEscape(_ close: @escaping () -> Void) -> some View {
        background { Button("", action: close).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }
}

private struct NumberedStep<Content: View>: View {
    @Environment(\.zoom) private var zoom
    let number: Int; let title: String; let detail: String
    @ViewBuilder var content: Content
    init(_ number: Int, _ title: String, _ detail: String, @ViewBuilder content: () -> Content) { (self.number, self.title, self.detail, self.content) = (number, title, detail, content()) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").monospacedDigit().foregroundStyle(Color.soft).frame(width: 14 * zoom, alignment: .trailing).accessibilityLabel("手順\(number)")
            VStack(alignment: .leading, spacing: 6) {
                Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(detail).help()
                content
            }
        }
        .accessibilityElement(children: .contain)
    }
}
