import AppKit
import GluonCore
import ServiceManagement
import SwiftUI

struct MacRegistration: Registration {
    private let agent = SMAppService.agent(plistName: "com.quantum-box.gluon-dev.agent.plist")

    var status: Registered {
        switch agent.status {
        case .enabled: .yes
        case .requiresApproval: .waiting
        default: .no
        }
    }
    func register() throws { try agent.register() }
    func unregister() async throws { try await agent.unregister() }
    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

let howLockingWorks = "ウインドウを閉じても、Gluonを終了しても、保管庫は開いたままです。閉じるには「ロック」を押すか、Macの画面をロックしてください。スリープ、10分の無操作、最後の本人確認から8時間でも、自動でロックします。"

struct AgentSetupView: View {
    let setup: AgentSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch setup.step {
            case .looking, .ready:
                ProgressView()
            case .explain:
                Text("Gluonの準備").font(.title.bold())
                Text("保管庫は、画面とは別の小さなプログラム（本体）が守ります。本体はログインすると自動で動き、Touch IDの確認も本体が出します。")
                Text(howLockingWorks)
                Text("次へ進むと、macOSが「バックグラウンド項目が追加されました」と知らせます。やめたいときは、システム設定の「ログイン項目と機能拡張」でいつでも止められます。").foregroundStyle(.secondary)
                Button("本体を登録する") { Task { await setup.register() } }.keyboardShortcut(.defaultAction)
            case .misplaced:
                Text("アプリケーションフォルダに入れてください").font(.title2.bold())
                Text("Gluonを「アプリケーション」フォルダへ移してから、そこで開き直してください。場所が変わると、本体が見つからなくなるためです。")
                Button("Gluonを終了") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
            case .approval:
                Text("macOSの許可が要ります").font(.title2.bold())
                Text("システム設定の「ログイン項目と機能拡張」で、「Gluon Dev」のバックグラウンドでの実行を許可してください。許可したら、この画面に戻ってください。")
                HStack {
                    Button("設定を開く") { setup.openSettings() }.keyboardShortcut(.defaultAction)
                    Button("許可したので続ける") { Task { await setup.look() } }
                }
            case .trouble(let why):
                Text("本体とつながりません").font(.title2.bold())
                Text(why.message)
                if why != .unsigned {
                    if why == .impostor {
                        Text("Gluonを更新した直後なら、「登録し直す」で直ることがあります。心当たりがなければ、パスワードを入れずにGluonを終了してください。").foregroundStyle(.secondary)
                    } else {
                        Text("登録し直しても、保管庫の中身は消えません。開いていた保管庫はロックされます。").foregroundStyle(.secondary)
                    }
                    HStack {
                        Button("もう一度確かめる") { Task { await setup.look() } }.keyboardShortcut(.defaultAction)
                        Button("登録し直す") { Task { await setup.registerAgain() } }
                    }
                }
            case .refusedByMac(let why):
                Text("本体を登録できませんでした").font(.title2.bold())
                Text(why)
                Text("何度試しても同じなら、システム設定の「ログイン項目と機能拡張」で「Gluon Dev」をオフにしてから、オンに戻してください。それでもだめなら、Macからログアウトすると、古い本体が止まります。保管庫の中身は消えません。").foregroundStyle(.secondary)
                HStack {
                    Button("もう一度試す") { Task { await setup.registerAgain() } }.keyboardShortcut(.defaultAction)
                    Button("設定を開く") { setup.openSettings() }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 460, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if setup.step == .approval { Task { await setup.look() } }
        }
    }
}

extension View {
    /// Keeps the window out of screenshots, recordings and shared screens. Each sheet is a window of its own.
    func unrecorded() -> some View { background(Unrecorded()) }
}

private struct Unrecorded: NSViewRepresentable {
    final class Marker: NSView {
        override func viewWillMove(toWindow window: NSWindow?) {
            window?.sharingType = .none
            super.viewWillMove(toWindow: window)
        }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}
