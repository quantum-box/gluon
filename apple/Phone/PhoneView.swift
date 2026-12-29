import GluonPhoneLink
import SwiftUI
import VisionKit

struct PhoneView: View {
    let model: PhoneModel
    @Environment(\.scenePhase) private var phase
    @State private var scanning = false
    @State private var leaving = false

    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 20) { content; result }.padding(20).frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity) }
                .safeAreaInset(edge: .bottom) { if let a = model.asked { buttons(a) } }
                .navigationTitle("Gluon Dev")
                .toolbar { if model.isPaired { Menu("設定", systemImage: "ellipsis.circle") { Button("Macとのつながりを消す", systemImage: "trash", role: .destructive) { leaving = true } } } }
        }
        // What is asked is nobody else's business.
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
        .task(id: phase) { if phase == .active { await model.watch() } }
        .task { if model.isPaired { await model.askToNotify() } }
        .sheet(isPresented: $scanning) { scanner }
        .confirmationDialog("つながりを消しますか？", isPresented: $leaving, titleVisibility: .visible) {
            Button("消す", role: .destructive) { model.unpair() }
        } message: { Text("このiPhoneでは許可できなくなります。Macの設定でも「外す」を押してください。") }
    }

    @ViewBuilder private var content: some View {
        if let a = model.asked {
            Label("Macからの確認", systemImage: "desktopcomputer").font(.headline).foregroundStyle(.secondary)
            Text("次のことを許可しますか？").font(.title2.bold())
            Text(verbatim: a.question.text).font(.body).lineSpacing(4).textSelection(.disabled)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            Text("自分かAIが今、頼んだものですか？ 心当たりがなければ断ってください。").foregroundStyle(.secondary)
            HStack(spacing: 4) { Text("残り"); Text(timerInterval: Date()...max(a.question.until, Date()), countsDown: true).monospacedDigit() }.foregroundStyle(.secondary)
        } else if model.isPaired {
            Label("Macとつながっています", systemImage: "checkmark.circle.fill").font(.title2.bold())
            Text("今、待っている確認はありません。AIが秘密を文字で取り出そうとすると、ここに出ます。").foregroundStyle(.secondary)
            if !model.canNotify { Text("通知を使えません。確認が来たときは、自分でこのアプリを開いてください。").foregroundStyle(.orange) }
        } else {
            Text("Macの確認に、このiPhoneで答える").font(.title2.bold())
            VStack(alignment: .leading, spacing: 12) {
                Text("1. MacのGluonを開き、ロックを解除します")
                Text("2. 設定（⌘,）の「スマホ」で「スマホを追加」を押します")
                Text("3. 下のボタンで、Macに出たQRコードを読み取ります")
            }
            Button { scanning = true } label: { Label("QRコードを読み取る", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.working)
        }
    }

    @ViewBuilder private var result: some View {
        switch model.told {
        case .nothing: EmptyView()
        case .good(let s): Label(s, systemImage: "checkmark")
        case .bad(let s): Label(s, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        }
    }

    private func buttons(_ a: Asked) -> some View {
        HStack(spacing: 12) {
            Button { Task { await model.answer(false, a) } } label: { Text("断る").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            Button { Task { await model.answer(true, a) } } label: { Label("許可", systemImage: "faceid").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
        }
        .controlSize(.large).disabled(model.working).padding(20).background(.bar)
    }

    @ViewBuilder private var scanner: some View {
        if DataScannerViewController.isSupported {
            Scanner { code in
                scanning = false
                Task { await model.pair(code) }
            }.ignoresSafeArea()
        } else { ContentUnavailableView("このiPhoneでは読み取れません", systemImage: "camera") }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let found: @MainActor (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let c = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: DataScannerViewController, context: Context) { try? c.startScanning() }

    @MainActor final class Coordinator: DataScannerViewControllerDelegate {
        private var found: (@MainActor (String) -> Void)?
        init(_ found: @escaping @MainActor (String) -> Void) { self.found = found }
        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let b) in items {
                guard let text = b.payloadStringValue, let act = found else { continue }
                found = nil // once
                s.stopScanning()
                act(text)
            }
        }
    }
}
