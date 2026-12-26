import SwiftUI
import AuthenticationServices
import os

private let log = Logger(subsystem: "com.quantum-box.autofill-spike", category: "app")

// Dummy data only. This app must never hold a real secret.
@main
struct SpikeApp: App {
    var body: some Scene { WindowGroup { ContentView().frame(width: 460, height: 300) } }
}

struct ContentView: View {
    @State private var status = "未確認"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("自動入力の検証（ダミー専用）").font(.headline)
            Text(status).textSelection(.enabled)
            Button("1. 自動入力を有効にする") {
                ASSettingsHelper.requestToTurnOnCredentialProviderExtension { _ in
                    Task { await refresh() }
                }
            }
            Button("設定を開く") { ASSettingsHelper.openCredentialProviderAppSettings { _ in } }
            Button("コードの設定を開く") { ASSettingsHelper.openVerificationCodeAppSettings { _ in } }
            Button("2. ダミーの候補を登録し直す") { Task { await register() } }
        }
        .padding()
        .task {
            await refresh()
            if await ASCredentialIdentityStore.shared.state().isEnabled { await register() }
        }
    }

    @MainActor private func refresh() async {
        let store = ASCredentialIdentityStore.shared
        let state = await store.state()
        let saved = await store.credentialIdentities(forService: nil, credentialIdentityTypes: [])
        let passwords = saved.filter { $0 is ASPasswordCredentialIdentity }.count
        let codes = saved.filter { $0 is ASOneTimeCodeCredentialIdentity }.count
        let passkeys = saved.filter { $0 is ASPasskeyCredentialIdentity }.count
        status = "有効: \(state.isEnabled ? "はい" : "いいえ")\n登録済み: パスワード \(passwords) / コード \(codes) / パスキー \(passkeys)"
        log.notice("enabled=\(state.isEnabled) passwords=\(passwords) codes=\(codes) passkeys=\(passkeys)")
    }

    // Two identifier styles, labelled so the browser shows which one matched.
    @MainActor private func register() async {
        let sites = [("domain", ASCredentialServiceIdentifier(identifier: "localhost", type: .domain)),
                     ("url", ASCredentialServiceIdentifier(identifier: "http://localhost:8765/", type: .URL))]
        let identities: [any ASCredentialIdentity] = sites.flatMap { name, site -> [any ASCredentialIdentity] in
            [ASPasswordCredentialIdentity(serviceIdentifier: site, user: "spike-\(name)", recordIdentifier: "password-\(name)"),
             ASOneTimeCodeCredentialIdentity(serviceIdentifier: site, label: "spike-\(name)", recordIdentifier: "otp-\(name)")]
        }
        do {
            try await ASCredentialIdentityStore.shared.saveCredentialIdentities(identities)
            log.notice("registered")
            await refresh()
        } catch {
            status = "登録に失敗: \(error.localizedDescription)"
            log.error("register-failed code=\((error as NSError).code)")
        }
    }
}
