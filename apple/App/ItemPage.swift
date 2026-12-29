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
                        Text(item.onlyPasskey ? "ログイン（パスキーだけ）" : item.kind.name).foregroundStyle(Color.soft)
                    }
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
                VStack(spacing: 0) { rows }.disabled(waiting)
                UseSection(model: model, desk: desk, item: item).disabled(waiting)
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
            MainButton("コードをコピー", "clock", key: "↩") { desk.doMain() }
            if item.hasSecret { SideButton("\(item.kind.secretName)をコピー", copySymbol, key: "⇧⌘C") { desk.copyMainSecret() } }
        case .show(let part):
            MainButton("\(item.name(of: part))を表示", "eye", key: "↩") { desk.doMain() }
            SideButton("\(item.name(of: part))をコピー", "doc.on.doc", key: "⇧⌘C") { desk.copy(part) }
        case .copyPublicKey:
            MainButton("公開鍵をコピー", "doc.on.doc", key: "↩") { desk.doMain() }
            if item.hasSecret { SideButton("\(item.kind.secretName)をコピー", key: "⇧⌘C") { desk.copyMainSecret() } }
        case .copy(.notes):
            MainButton("メモをコピー", "doc.on.doc", key: "↩") { desk.doMain() }
            SideButton("隠す", "eye.slash", key: "⌘R") { desk.toggleMainSecret() }
        case .copy(let part):
            MainButton("\(item.name(of: part))をコピー", copySymbol, key: "↩") { desk.doMain() }
            if item.hasCode { SideButton("コードをコピー", "clock", key: "⌥⌘C") { desk.copyCode() } }
        case nil:
            if item.onlyPasskey { Text("コピーするものはありません。パスキーは取り出せない鍵です。").foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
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
        return (item.kind == .login ? name + secret : (item.publicKey == nil ? [] : [.publicKey]) + secret + name) + (item.hasCode ? [.code] : [])
            + item.sites.indices.map(Row.site) + item.passkeys.indices.map(Row.passkey) + item.fields.indices.map(Row.field)
            + (item.hasNotes && item.kind != .note ? [.notes] : [])
    }

    @ViewBuilder private var rows: some View {
        if item.kind == .note, item.hasNotes {
            Hairline()
            Group {
                if let text = model.revealed[.notes] { Text(verbatim: text).lineSpacing(6).textSelection(.enabled) } else { Text("メモを隠しています").foregroundStyle(Color.soft) }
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
            FieldRow("ユーザー名", last: last) { Stored(item.username.visible) } action: { IconButton("doc.on.doc", "ユーザー名をコピー（⇧⌘U）") { desk.copyUsername() } }
        case .publicKey:
            FieldRow("公開鍵", last: last) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.publicKey ?? "").styled(.callout, mono: true).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text("人に見せてよい方です。GitHubなどに登録します。").help()
                }
            }
        case .secret:
            FieldRow(item.kind.secretName, last: last) {
                VStack(alignment: .leading, spacing: 3) {
                    value(.secret)
                    if item.kind == .sshKey { Text(item.whoHoldsTheKey).help() }
                }
            } action: { eye(.secret, key: "（⌘R）") }
        case .code: CodeRow(model: model, desk: desk, last: last)
        case .site(let i):
            let site = item.sites[i], parts = site.parts
            FieldRow("サイト", last: last) { SiteText(host: parts.host, path: parts.path, whole: item.kind == .login ? site.wholeSite : nil) } action: {
                if site.link != nil { IconButton("arrow.up.right", i == 0 ? "サイトを開く（⌘O）" : "サイトを開く") { desk.open(site) } }
            }
        case .passkey(let i):
            let k = item.passkeys[i]
            FieldRow("パスキー", last: last) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: k.site.visible).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: k.user.isBlank ? "ユーザー名なし" : "ユーザー名: \(k.user.visible)").fixedSize(horizontal: false, vertical: true)
                    Text("Safariでのログインに使えます。Chromeでは、まだ試していません。").help()
                }.accessibilityElement(children: .combine)
            }
        case .field(let i):
            // The list says only that it is there, also when it needs no hiding.
            FieldRow(item.name(of: .field(i)), last: last) { value(.field(i)) } action: { eye(.field(i)); copy(.field(i)) }
        case .notes:
            FieldRow("メモ", last: last) { value(.notes) } action: { eye(.notes); copy(.notes) }
        }
    }

    @ViewBuilder private func value(_ part: SecretPart) -> some View {
        if let text = model.revealed[part] { Stored(text, mono: part != .notes) } else { Hidden(name: item.name(of: part)) }
    }
    private func eye(_ part: SecretPart, key: String = "") -> some View {
        let shown = model.revealed[part] != nil
        return IconButton(shown ? "eye.slash" : "eye", "\(item.name(of: part))を\(shown ? "隠す" : "表示")\(key)") { desk.show(part) }
    }
    private func copy(_ part: SecretPart) -> some View { IconButton("doc.on.doc", "\(item.name(of: part))をコピー") { desk.copy(part) } }
}

/// Only this row is drawn again every second.
private struct CodeRow: View {
    let model: AppModel
    let desk: Desk
    let last: Bool

    var body: some View {
        FieldRow("コード", last: last) {
            if let code = model.code {
                TimelineView(.periodic(from: .now, by: 1)) { t in
                    let left = Int(code.until.timeIntervalSince(t.date).rounded(.up))
                    if left > 0 { CodeText(code: code.text, left: left, period: left > 30 ? 60 : 30) } else { Hidden(name: "ワンタイムコード") }
                }
            } else { Hidden(name: "ワンタイムコード") }
        } action: {
            IconButton(model.code == nil ? "eye" : "eye.slash", model.code == nil ? "コードを表示" : "コードを隠す") { desk.showCode() }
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
                    Text("この項目は読めません")
                }
                .styled(.title, .semibold).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                Facts([
                    ("起きたこと", "書き換えられているか、壊れています。どの項目だったかは分かりません。"),
                    ("今の状態", "ほかの項目は使えます。この項目がある間は、新しいバックアップと鍵の入れ替えはできません。"),
                    ("次にすること", "この項目を削除すると、バックアップと鍵の入れ替えがまた使えます。前のバックアップに残っているかもしれませんが、復元すると、ほかの項目もその時点に戻ります。"),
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
        MainButton("バックアップを確かめる…") { desk.sheet = .verify }
        SideButton("この項目を削除…", danger: true) { desk.delete() }.disabled(!desk.canSave)
    }
}
