import GluonCore
import SwiftUI

struct EditorSheet: View {
    let model: AppModel
    let item: Item?
    @State var draft: Draft
    @State private var attempt = Attempt()
    /// One for the life of the sheet, so pressing save again cannot add the item twice.
    @State private var request = UUID()
    @Environment(\.dismiss) private var dismiss

    private var secretName: String { draft.kind == .login ? "パスワード" : draft.kind == .sshKey ? "SSH鍵" : "秘密の値" }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    if item == nil {
                        Picker("種類", selection: $draft.kind) { ForEach(Kind.allCases) { Text($0.name) } }
                    }
                    TextField("名前", text: $draft.title)
                    TextField("ユーザー名", text: $draft.username)
                    Saved(title: secretName, exists: item?.hasSecret ?? false, text: $draft.secret, removes: $draft.removesSecret) { prompt in
                        if draft.kind == .sshKey {
                            TextField(secretName, text: $draft.secret, prompt: prompt, axis: .vertical).lineLimit(1...6).font(.body.monospaced())
                        } else {
                            TextField(secretName, text: $draft.secret, prompt: prompt).font(.body.monospaced())
                        }
                        if draft.kind == .login { Button("作る") { draft.secret = randomPassword() } }
                    }
                    Saved(title: "ワンタイムコードの設定", exists: item?.hasCode ?? false, text: $draft.oneTimeCode, removes: $draft.removesCode) {
                        TextField("ワンタイムコードの設定", text: $draft.oneTimeCode, prompt: $0 ?? Text("設定キー、またはotpauth://…")).font(.body.monospaced())
                    }
                }
                Section("使える場所") {
                    ForEach($draft.addresses) { $a in
                        HStack {
                            TextField("アドレス", text: $a.site.url, prompt: Text("https://example.com")).labelsHidden()
                            Toggle("同じサイト全体", isOn: $a.site.wholeSite)
                            Button("消す", systemImage: "minus.circle") { draft.addresses.removeAll { $0.id == a.id } }.labelStyle(.iconOnly)
                        }
                    }
                    Button("アドレスを足す") { draft.addresses.append(.init()) }
                }
                Section("追加の欄") {
                    ForEach($draft.fields) { $f in
                        HStack {
                            TextField("名前", text: $f.name, prompt: Text("名前")).labelsHidden()
                            TextField("値", text: $f.value, prompt: Text(f.saved == nil ? "値" : "変えない")).labelsHidden()
                            Toggle("隠す", isOn: $f.hidden)
                            Button("消す", systemImage: "minus.circle") { draft.fields.removeAll { $0.id == f.id } }.labelStyle(.iconOnly)
                        }
                    }
                    Button("欄を足す") { draft.fields.append(.init()) }
                }
                Section("メモ") {
                    if let item, draft.notesAreHidden {
                        Button("メモを表示して編集") { attempt { draft.show(notes: try await model.notes(of: item)) } }
                    } else {
                        TextEditor(text: $draft.notes).frame(minHeight: 70)
                    }
                }
            }
            .formStyle(.grouped)
            SheetButtons(attempt: attempt, action: "保存", enabled: draft.isComplete) {
                if let item { try await model.edit(item, draft.patch) } else { try await model.add(draft.kind, draft.patch, request: request) }
                dismiss()
            }
        }
        .frame(width: 560, height: 560)
        .interactiveDismissDisabled()
    }
}

/// A saved secret is not read just to edit something else. It goes only when asked to.
private struct Saved<Content: View>: View {
    let title: String
    let exists: Bool
    @Binding var text: String
    @Binding var removes: Bool
    @ViewBuilder let content: (_ prompt: Text?) -> Content

    var body: some View {
        if removes {
            LabeledContent(title) {
                Text("保存すると消えます").foregroundStyle(.red)
                Button("消さない") { removes = false }
            }
        } else {
            HStack {
                content(exists ? Text("変えない") : nil)
                if exists { Button("消す") { (removes, text) = (true, "") } }
            }
        }
    }
}

struct SheetButtons: View {
    let attempt: Attempt
    let action: String
    var enabled = true
    let run: @MainActor () async throws -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            AttemptStatus(attempt: attempt)
            Spacer()
            Button("やめる", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(attempt.running)
            Button(action) { attempt(run) }.keyboardShortcut(.defaultAction).disabled(!enabled || attempt.running)
        }
        .padding()
    }
}
