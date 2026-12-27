import AppKit
import GluonCore
import SwiftUI

/// Only for what is no secret. The agent copies secrets, and takes them away again.
@MainActor enum Clip {
    static var put: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }
}

/// Something to paste into a terminal. Always shown whole, because whoever runs it must be able to read it.
struct CommandBox: View {
    let model: AppModel
    let name: String
    let text: String
    /// The page under it tells what was copied.
    let told: Bool
    @State private var copied = 0

    init(_ name: String, _ text: String, _ model: AppModel, told: Bool = false) { (self.name, self.text, self.model, self.told) = (name, text, model, told) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: text).styled(.callout, mono: true).textSelection(.enabled).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel("\(name)、\(text)")
            IconButton(copied > 0 ? "checkmark" : "doc.on.doc", "\(name)をコピー") {
                Clip.put(text)
                model.plainCopied(told ? name : nil)
                copied += 1
                if !told { announce("\(name)をコピーしました") }
            }
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 8).background(.primary.opacity(0.06), in: .rect(cornerRadius: 6))
        .task(id: copied) {
            guard copied > 0 else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = 0 }
        }
    }
}

/// Folded away until it is wanted. A button, so that the keyboard and VoiceOver reach it like any other.
struct Fold<Content: View>: View {
    @Environment(\.zoom) private var zoom
    let title: String
    var says = ""
    @Binding var open: Bool
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { open.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").styled(.small, .semibold).foregroundStyle(Color.soft).frame(width: 12 * zoom)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).fontWeight(.medium)
                        if !open, !says.isEmpty { Text(says).help() }
                    }
                    Spacer(minLength: 0)
                }.contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(open ? "開いています" : "閉じています。\(says)")
            if open { content }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// On the page of an item: what may be used without a question, and how `vlt` names its fields.
struct UseSection: View {
    let model: AppModel
    let desk: Desk
    let item: Item
    @State private var open: Bool

    init(model: AppModel, desk: Desk, item: Item) {
        (self.model, self.desk, self.item) = (model, desk, item)
        _open = State(initialValue: !item.rules.isEmpty || item.publicKey != nil || item.kind == .token)
    }

    private var references: [Reference] { item.references(among: model.items) }

    var body: some View {
        Fold(title: item.kind == .sshKey ? "Git、ターミナル、AIで使う" : "ターミナルとAIで使う", open: $open) {
            VStack(alignment: .leading, spacing: 22) {
                if item.kind != .note { rules }
                names
            }
        }
        .padding(.top, 22)
        // Also one that another window added.
        .onChange(of: item.rules.isEmpty) { if !item.rules.isEmpty { open = true } }
    }

    // MARK: Rules

    private var rules: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("自動で使うルール")
            if item.rules.isEmpty { Text(noRule).help() } else {
                Text(Rule.anybody + (item.rules.contains { $0.http != nil } ? Rule.unlimited : "")).help()
                VStack(spacing: 0) {
                    ForEach(item.rules) { r in
                        Hairline()
                        row(r).padding(.vertical, 12)
                    }
                    Hairline()
                }
            }
            if desk.mayAddRule(to: item) || item.publicKey != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { ruleButtons }.fixedSize()
                    VStack(alignment: .leading, spacing: 8) { ruleButtons }
                }
            } else if item.rules.count >= Rule.most { Text("ルールは、1つの項目に\(Rule.most)個までです。").help() }
        }
    }
    @ViewBuilder private var ruleButtons: some View {
        if desk.mayAddRule(to: item) { SideButton(item.kind == .sshKey ? "Gitの署名を許す…" : "ルールを作る…", "plus") { desk.addRule() }.disabled(!desk.canSave) }
        if item.publicKey != nil { SideButton("Gitの設定の手順…") { desk.explainGit() }.disabled(desk.busy) }
    }
    private var noRule: String {
        let secret = item.kind.secretName
        if item.kind == .sshKey {
            return item.publicKey == nil ? "この鍵では、Gitの署名はできません。使えるのは、Ed25519の鍵だけです。" : "まだありません。許すまで、この鍵は署名に使えません。許すと、決めた回数の中なら、確認なしでGitに署名できます。"
        }
        return item.hasSecret ? "まだありません。ルールを作ると、決めた送り先にだけ、確認なしで\(secret)を付けて送れます。頼んだAIには、\(secret)を見せません。" : "\(secret)がないので、ルールは作れません。"
    }

    private func row(_ r: Rule) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(verbatim: r.shortName).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                TextButton("変える…") { desk.change(r) }.accessibilityLabel("ルール「\(r.shortName)」を変える").fixedSize()
                TextButton("やめる") { if !isRepeat { desk.stop(r) } }.accessibilityLabel("ルール「\(r.shortName)」をやめる").help("確認なしで、すぐに止めます").fixedSize()
            }
            .disabled(!desk.canSave || model.settling)
            Facts(r.facts).styled(.callout)
            if let command = r.command {
                CommandBox("AIに渡すコマンド", command, model, told: true)
                if r.commandNeedsMore { Text("「続き」の所は、頼む内容に合わせて書き換えます。").help() }
                if r.commandMayHaveBody { Text("本文を送るときは、最後に --stdin と -H 'Content-Type: application/json' を足して、本文を標準入力から渡します。").help() }
            } else if r.http != nil { Text("名前に見えない文字があるので、コマンドを出せません。「変える…」で、名前を打ち直してください。").help() }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Names

    private var names: some View {
        VStack(alignment: .leading, spacing: 12) {
            title("欄の指し方")
            if let why = item.whyNoReference(among: model.items) { Text(why).help() } else if references.isEmpty { Text("指せる欄はありません。").help() } else {
                Text("設定ファイルやコマンドに、中身の代わりに書く文字です。vlt read で読むたびに、Gluonが確認を出します。読んだ中身は、頼んだプログラムに見えます。").help()
                VStack(spacing: 0) {
                    ForEach(references) { r in
                        FieldRow(r.label, last: r == references.last) { Text(verbatim: r.text).styled(.callout, mono: true).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } action: {
                            IconButton("doc.on.doc", "\(r.label)の指し方をコピー") { desk.put(r.text, as: "\(r.label)の指し方") }
                            IconButton("terminal", "\(r.label)を読むコマンドをコピー") { desk.put(r.command, as: "\(r.label)を読むコマンド") }
                        }
                    }
                }
            }
            TextButton("vltを使えるようにする…") { desk.explainTerminal() }.disabled(desk.busy)
        }
    }
    private func title(_ text: String) -> some View { Text(text).fontWeight(.semibold).accessibilityAddTraits(.isHeader) }
}
