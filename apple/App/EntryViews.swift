import GluonCore
import SwiftUI

/// Suggests a strong password first, because people's own are the weakest part of a vault.
struct NewPassword: View {
    let model: AppModel
    @Binding var password: String
    /// Empty until the same password has been typed twice and is strong enough.
    @Binding var accepted: Bool
    @State private var typed = ""
    @State private var strong = false
    @State private var visible = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Group {
                    if visible { TextField("新しいパスワード", text: $password, axis: .vertical).lineLimit(1...3) } else { SecureField("新しいパスワード", text: $password) }
                }
                .font(.body.monospaced())
                Button("表示", systemImage: visible ? "eye.slash" : "eye") { visible.toggle() }.labelStyle(.iconOnly)
                Button("別の案") { Task { await suggest() } }
            }
            SecureField("確認のため、もう一度入力", text: $typed)
            Group {
                if !password.isEmpty && !strong {
                    Label("弱すぎます。12文字以上の、推測されにくいものに", systemImage: "xmark.circle").foregroundStyle(.red)
                } else if !typed.isEmpty && typed != password {
                    Label("2回の入力が違います", systemImage: "xmark.circle").foregroundStyle(.red)
                } else {
                    Text("紙に書いて、安全な場所に置いてください。忘れると、復旧コードなしでは誰も開けられません。").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
        }
        .textFieldStyle(.roundedBorder)
        .task { if password.isEmpty { await suggest() } }
        .task(id: password) {
            // The field wraps so that all of it can be copied to paper; return must not become part of it.
            guard !password.contains(where: \.isNewline) else { return password.removeAll(where: \.isNewline) }
            strong = false
            strong = (try? await model.isStrong(password)) ?? false
            update()
        }
        .onChange(of: typed) { update() }
    }

    private func suggest() async {
        if let words = try? await model.suggestPassword() { (password, typed) = (words, "") }
    }
    private func update() { accepted = strong && typed == password }
}

struct CredentialFields: View {
    @Binding var useCode: Bool
    @Binding var text: String
    var password = "マスターパスワード"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if useCode {
                TextField("復旧コード", text: $text).font(.body.monospaced())
            } else {
                SecureField(password, text: $text)
            }
            Button(useCode ? "パスワードを使う" : "復旧コードを使う") { (useCode, text) = (!useCode, "") }
                .buttonStyle(.link)
        }
        .textFieldStyle(.roundedBorder)
    }
}

struct SetupView: View {
    let model: AppModel
    @State private var password = ""
    @State private var accepted = false
    @State private var attempt = Attempt()
    @State private var restoring = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("保管庫を作る").font(.title.bold())
            Text("この1つのパスワードで、ほかの全部を守ります。").foregroundStyle(.secondary)
            NewPassword(model: model, password: $password, accepted: $accepted)
            AttemptStatus(attempt: attempt)
            HStack {
                Button("バックアップから復元…") { restoring = true }
                Spacer()
                Button("作る") { attempt { try await model.create(password: password) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!accepted || attempt.running)
            }
        }
        .frame(width: 460)
        .sheet(isPresented: $restoring) { RestoreSheet(model: model).unrecorded() }
    }
}

struct UnlockView: View {
    let model: AppModel
    @State private var useCode = false
    @State private var text = ""
    @State private var attempt = Attempt()
    @FocusState private var focused: Bool
    @State private var rescuing = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("保管庫はロックされています").font(.title2.bold())
            if model.touchID {
                Button("Touch IDで開く", systemImage: "touchid") { attempt { try await model.unlockByTouch() } }
                    .controlSize(.large)
                    .disabled(attempt.running)
            }
            CredentialFields(useCode: $useCode, text: $text).focused($focused).onSubmit(unlock)
            AttemptStatus(attempt: attempt)
            Button("開く", action: unlock)
                .keyboardShortcut(.defaultAction)
                .disabled(text.isEmpty || attempt.running)
            Button("開けないとき…") { rescuing = true }.buttonStyle(.link)
        }
        .frame(width: 340)
        .onAppear { focused = true }
        .task(id: attempt.running) { if !attempt.running { await model.refreshTouchID() } }
        .sheet(isPresented: $rescuing) {
            RescueView(model: model).id(model.locks).padding().unrecorded()
            Button("戻る") { rescuing = false }.keyboardShortcut(.cancelAction).padding(.bottom)
        }
    }

    private func unlock() {
        let credential = useCode ? Credential.recoveryCode(text) : .password(text)
        text = ""
        attempt { try await model.unlock(credential) }
    }
}
