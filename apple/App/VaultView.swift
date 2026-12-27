import AppKit
import GluonCore
import SwiftUI

struct VaultView: View {
    @Bindable var model: AppModel
    @State private var sheet: Sheet?

    enum Sheet: Identifiable, Hashable {
        case add, recovery, rotation, backup, verify, importing
        var id: Self { self }
    }

    var body: some View {
        NavigationSplitView {
            List(model.shown, selection: $model.selection) { item in
                HStack(spacing: 10) {
                    Image(systemName: item.damaged ? "exclamationmark.triangle" : item.kind.symbol).foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading) {
                        Text(item.damaged ? "読めない項目" : item.title).lineLimit(1)
                        if !item.username.isEmpty { Text(item.username).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
                .padding(.vertical, 2)
            }
            .overlay {
                if model.items.isEmpty {
                    ContentUnavailableView("まだ何もありません", systemImage: "tray", description: Text("右上の＋で追加できます"))
                } else if model.shown.isEmpty {
                    ContentUnavailableView.search(text: model.search)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("ウインドウを閉じても、Gluonを終了しても、ロックはかかりません。ロックは⌘Lです。")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
            .searchable(text: $model.search, placement: .sidebar, prompt: "検索")
        } detail: {
            VStack(spacing: 0) {
                StatusBanner(model: model) { sheet = .rotation }
                if let item = model.selected {
                    if item.damaged { DamagedView(model: model, item: item) } else { ItemView(model: model, item: item).id(item.revision) }
                } else {
                    ContentUnavailableView("項目を選んでください", systemImage: "key")
                }
            }
            .toolbar {
                Button("追加", systemImage: "plus") { sheet = .add }.keyboardShortcut("n")
                Menu("保管庫", systemImage: "gearshape") {
                    Button("1Passwordから取り込む…") { sheet = .importing }
                    Divider()
                    Button("バックアップを作る…") { sheet = .backup }
                    Button("バックアップを確かめる…") { sheet = .verify }
                    Divider()
                    Button("復旧コードを作る…") { sheet = .recovery }
                    Button("パスワードと鍵を入れ替える…") { sheet = .rotation }
                }
                Button("ロック", systemImage: "lock") { model.lock() }
            }
        }
        .sheet(item: $sheet) { s in
            Group {
                switch s {
                case .add: EditorSheet(model: model, item: nil, draft: Draft())
                case .recovery: RecoverySheet(model: model)
                case .rotation: RotationSheet(model: model)
                case .backup: BackupSheet(model: model)
                case .verify: VerifySheet(model: model)
                case .importing: ImportSheet(model: model)
                }
            }
            .unrecorded()
        }
    }
}

private struct StatusBanner: View {
    let model: AppModel
    let rotate: () -> Void
    @State private var attempt = Attempt()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.status {
            case .normal: EmptyView()
            case .unconfirmed: Text("控えを更新できませんでした。読めますが、保存はできません。一度ロックして開き直してください。")
            case .interrupted:
                Text("鍵の入れ替えが途中で止まっています。今は昔の鍵のままで、保存はできません。")
                HStack {
                    Button("やり直す…", action: rotate)
                    Button("取り消す") { attempt { try await model.cancelRotation() } }
                }
            case .replaced: Text("途中だった鍵の入れ替えを終えました。")
            }
            if let origin = model.origin, origin != .matchesKnown {
                Text("この保管庫は、前の保管庫かバックアップから移したものです。\(origin.message)。前の復旧コードは使えません。")
            }
            AttemptStatus(attempt: attempt)
        }
        .font(.callout)
        .padding(model.status == .normal && (model.origin ?? .matchesKnown) == .matchesKnown ? 0 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.15))
    }
}

private struct DamagedView: View {
    let model: AppModel
    let item: Item
    @State private var deleting = false
    @State private var attempt = Attempt()

    var body: some View {
        ContentUnavailableView {
            Label("この項目は読めません", systemImage: "exclamationmark.triangle")
        } description: {
            Text("書き換えられているか、壊れています。ほかの項目は使えます。前に作ったバックアップがあれば、そこに残っているかもしれません。この項目がある間は、新しいバックアップと鍵の入れ替えはできません。")
        } actions: {
            Button("削除…", role: .destructive) { deleting = true }
            AttemptStatus(attempt: attempt)
        }
        .confirmationDialog("読めない項目を削除しますか？", isPresented: $deleting) {
            Button("削除", role: .destructive) { attempt { try await model.delete(item) } }
        } message: {
            Text("元に戻せません。")
        }
    }
}

struct ItemView: View {
    let model: AppModel
    let item: Item
    @State private var editing: Draft?
    @State private var deleting = false
    @State private var attempt = Attempt()

    var body: some View {
        Form {
            Section {
                LabeledContent("種類", value: item.kind.name)
                if !item.username.isEmpty {
                    LabeledContent("ユーザー名") {
                        Text(item.username).textSelection(.enabled)
                        Button("コピー", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.username, forType: .string)
                        }
                    }
                }
                if item.hasSecret { SecretRow(model: model, attempt: attempt, title: item.kind == .login ? "パスワード" : "秘密の値", part: .secret) }
                if item.hasCode { CodeRow(model: model, attempt: attempt) }
            }
            if !item.sites.isEmpty {
                Section("使える場所") {
                    ForEach(Array(item.sites.enumerated()), id: \.offset) { _, s in
                        LabeledContent(s.url, value: s.wholeSite ? "同じサイト全体" : "このアドレスだけ")
                    }
                }
            }
            if !item.fields.isEmpty {
                Section("追加の欄") {
                    ForEach(Array(item.fields.enumerated()), id: \.offset) { i, f in
                        SecretRow(model: model, attempt: attempt, title: f.name, part: .field(i))
                    }
                }
            }
            if !item.passkeys.isEmpty {
                Section("パスキー") {
                    ForEach(Array(item.passkeys.enumerated()), id: \.offset) { _, k in LabeledContent(k.site, value: k.user) }
                }
            }
            if item.hasNotes {
                Section("メモ") { SecretRow(model: model, attempt: attempt, title: "メモ", part: .notes) }
            }
            AttemptStatus(attempt: attempt)
        }
        .formStyle(.grouped)
        .labelStyle(.iconOnly)
        .navigationTitle(item.title)
        .toolbar {
            Button("編集") { editing = Draft(item) }
            Button("削除", systemImage: "trash", role: .destructive) { deleting = true }
        }
        .sheet(item: $editing) { EditorSheet(model: model, item: item, draft: $0).unrecorded() }
        .confirmationDialog("「\(item.title)」を削除しますか？", isPresented: $deleting) {
            Button("削除", role: .destructive) { attempt { try await model.delete(item) } }
        } message: {
            Text("元に戻せません。")
        }
    }
}

/// Every value is asked for one at a time, because the agent checks who is there each time.
private struct SecretRow: View {
    let model: AppModel
    let attempt: Attempt
    let title: String
    let part: SecretPart

    var body: some View {
        LabeledContent(title) {
            if let text = model.revealed[part] {
                Text(text).font(.body.monospaced()).textSelection(.enabled)
            } else {
                Text("••••••••").foregroundStyle(.secondary)
            }
            Button(model.revealed[part] == nil ? "表示" : "隠す", systemImage: model.revealed[part] == nil ? "eye" : "eye.slash") {
                if model.revealed[part] == nil { attempt { try await model.reveal(part) } } else { model.hide(part) }
            }
            Button("コピー", systemImage: "doc.on.doc") { attempt { try await model.copy(part) } }
        }
    }
}

private struct CodeRow: View {
    let model: AppModel
    let attempt: Attempt

    var body: some View {
        LabeledContent("ワンタイムコード") {
            TimelineView(.periodic(from: .now, by: 1)) { t in
                let left = Int((model.code?.until.timeIntervalSince(t.date) ?? 0).rounded(.up))
                HStack {
                    Text(left > 0 ? model.code?.text ?? "" : "······").font(.title3.monospaced())
                    if left > 0 { Text("\(left)秒").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                }
            }
            Button("表示", systemImage: "eye") { attempt { try await model.revealCode() } }
            Button("コピー", systemImage: "doc.on.doc") { attempt { try await model.copyCode() } }
        }
    }
}

extension Draft: Identifiable {
    public var id: String { "draft" }
}

extension Kind {
    var symbol: String {
        switch self {
        case .login: "person.badge.key"
        case .note: "note.text"
        case .token: "chevron.left.forwardslash.chevron.right"
        case .sshKey: "terminal"
        }
    }
}
