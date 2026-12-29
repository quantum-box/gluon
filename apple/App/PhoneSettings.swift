import CoreImage.CIFilterBuiltins
import GluonCore
import SwiftUI

/// The phone that may say yes when nobody is at the Mac.
struct PhoneSettings: View {
    let model: AppModel
    @State private var adding = false
    @State private var asking: Asking

    /// Only for pictures of it.
    private let showing: PhoneState?

    init(model: AppModel, showing: PhoneState? = nil) {
        (self.model, self.showing) = (model, showing)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Section {
            if let phone = showing ?? model.phone, phone.possible {
                if let name = phone.name {
                    LabeledContent("答えられるスマホ") {
                        HStack {
                            Text(verbatim: name).foregroundStyle(Color.soft)
                            Button("外す") { Task { await asking.quietly { try await model.removePhone() } } }
                        }
                    }
                    LabeledContent("ロック中の確認") {
                        Text(phone.opens ? "1件ずつ許可できます" : "次にマスターパスワードで開いた後から使えます").foregroundStyle(phone.opens ? Color.soft : Color.warn)
                    }
                } else {
                    LabeledContent("答えられるスマホ") {
                        Button("スマホを追加…") { adding = true }.disabled(model.phase != .open)
                    }
                    if model.phase != .open { Text("追加するには、先にロックを解除してください。").styled(.callout).foregroundStyle(Color.warn) }
                }
            } else { Text("このGluonは、スマホとつなぐ機能なしで作られています。").foregroundStyle(Color.soft) }
        } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        Section {
            Text("ターミナルやAIが vlt read で秘密を取り出すとき、Macの確認と同時に、スマホにも出します。顔か指で、先に答えた方が効きます。").help()
            Text("Macがロック中でも、スマホで許可すると、その1件だけを渡して、すぐに閉じます。ほかのプログラムからは、ロックされたままに見えます。").help()
            Text("確認は暗号化して、中継サーバーを通します。サーバーには、大きさ、時刻、通信元のアドレスしか分かりません。").help()
        }
        .task { await model.refreshPhone() }
        .onChange(of: model.phase) { Task { await model.refreshPhone() } }
        .sheet(isPresented: $adding) { PairSheet(model: model).guarded() }
    }
}

struct PairSheet: View {
    let model: AppModel
    @State private var code: String?
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    /// Tests give the code.
    init(model: AppModel, code: String? = nil) {
        self.model = model
        _code = State(initialValue: code)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: "スマホを追加する", width: 460) {
            Text("スマホの「Gluon Dev」（AndroidかiPhone）を開き、このQRコードを読み取ってください。その後、このMacで本人を確かめます。").fixedSize(horizontal: false, vertical: true)
            if let picture = code.flatMap(Self.picture) {
                Image(nsImage: picture).interpolation(.none).resizable().frame(width: 220, height: 220).padding(12).background(.white, in: .rect(cornerRadius: 8))
                    .frame(maxWidth: .infinity).accessibilityLabel("スマホで読み取るQRコード")
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 244) }
            Text("5分で無効になります。このQRコードは、ほかの人に見せないでください。").help()
        } buttons: { SideButton("やめる") { dismiss() }.keyboardShortcut(.cancelAction) } told: {
            if asking.outcome != .none, !asking.waiting { OutcomeLine(outcome: asking.outcome) }
        }
        .task {
            guard code == nil else { return }
            await asking(refused: "登録していません。もう一度やり直してください") {
                code = try await model.startPairing()
                try await model.finishPairing()
                dismiss()
                return nil
            }
        }
        .onDisappear { if model.phone?.name == nil { Task { try? await model.removePhone() } } }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private static func picture(_ code: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(code.utf8)
        guard let image = f.outputImage else { return nil }
        let r = NSCIImageRep(ciImage: image)
        let out = NSImage(size: r.size)
        out.addRepresentation(r)
        return out
    }
}
