import ServiceManagement
import SwiftUI

@main
struct SpikeApp: App {
    @State private var lines: [String] = []
    private let agent = SMAppService.agent(plistName: "com.quantum-box.gluon-dev.agent.plist")

    var body: some Scene {
        Window("Gluon 動作確認", id: "main") {
            VStack(alignment: .leading, spacing: 10) {
                Text("ダミー専用。上から順に押してください").font(.headline)
                Button("1 本体を登録してつなぐ") {
                    run {
                        do { try agent.register() } catch { return "NG 登録: \(error.localizedDescription)（状態 \(agent.status.rawValue)）" }
                        if agent.status == .requiresApproval {
                            SMAppService.openSystemSettingsLoginItems()
                            return "開いた設定で「Gluon Check」を許可し、もう一度「1」を押してください"
                        }
                        return await ask { $0.hello($1) }
                    }
                }
                Button("2 キーチェーンとTouch IDの準備") {
                    run {
                        let first = await ask { $0.keychain($1) }
                        return first + "\n" + (await ask { $0.enroll($1) })
                    }
                }
                Button("3 Touch IDで開く") { run { await ask { $0.unlock("ダミーの保管庫を開く", $1) } } }
                Button("4 10秒後にTouch ID（その間にChromeを全画面にする）") {
                    run {
                        try? await Task.sleep(for: .seconds(10))
                        return await ask { $0.unlock("Chromeの上に出るかの確認", $1) }
                    }
                }
                Button("終わったら：本体の登録を消す") {
                    run {
                        do { try await agent.unregister(); return "OK 登録を消しました" } catch { return "NG \(error.localizedDescription)" }
                    }
                }
                Divider()
                ScrollView { Text(lines.joined(separator: "\n")).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
            }
            .padding()
            .frame(width: 460, height: 380)
        }
    }

    private func run(_ work: @escaping @MainActor () async -> String) {
        Task { @MainActor in lines.append(await work()) }
    }
}
