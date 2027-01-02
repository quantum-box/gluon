import GluonPhoneLink
import SwiftUI
import VisionKit

/// The owner's items, and the questions of the Mac.
struct RootView: View {
    enum Part: Hashable { case items, codes, generator, questions, settings }

    @Bindable var vault: VaultModel
    let phone: PhoneModel
    @State var part = Part.items
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TabView(selection: $part) {
            Tab("Items", systemImage: "key", value: Part.items) { VaultView(model: vault) }
            Tab("Codes", systemImage: "clock", value: Part.codes) { CodesPage(model: vault) }
            Tab("Generator", systemImage: "wand.and.sparkles", value: Part.generator) {
                GeneratorPage(model: vault) { made in
                    part = .items
                    vault.add(secret: made)
                }
            }
            Tab("Mac", systemImage: "desktopcomputer", value: Part.questions) { PhoneView(model: phone) }.badge(phone.asked == nil ? 0 : 1)
            Tab("Settings", systemImage: "gearshape", value: Part.settings) { SettingsPage(model: vault) { part = .items } }
        }
        .tint(Color.mark)
        // Above all parts, because more than one of them leads here.
        .sheet(item: $vault.backup, onDismiss: vault.dropBackup) { BringView(model: vault, backup: $0) }
        // Only the page itself ends it. While the vault is locked it is out of sight, and what was typed waits.
        .sheet(item: Binding(get: { vault.step == .open ? vault.editing : nil }, set: { _ in })) { EditorPage(model: vault, editing: $0).tint(Color.mark) }
        .overlay(alignment: .bottom) {
            if let n = vault.note { Text(n).font(.subheadline).padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial, in: .capsule).padding(.bottom, 72).transition(.opacity) }
        }
        .animation(.default, value: vault.note)
        // What is in here is nobody else's business.
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
        .task(id: phase) { if phase == .active { await phone.watch() } }
        .task { await vault.watch() }
        .task { if phone.isPaired { await phone.askToNotify() } }
        .onChange(of: phase, initial: true) {
            switch phase {
            case .active: Task { await vault.appear() }
            case .background: vault.lock()
            default: break
            }
        }
        // Somebody waits for the answer.
        .onChange(of: phone.asked) { if phone.asked != nil { part = .questions } }
        .onOpenURL { file in
            part = .items
            vault.choose(file)
        }
    }
}

struct PhoneView: View {
    let model: PhoneModel
    @State private var scanning = false
    @State private var leaving = false

    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 20) { content; result }.padding(20).frame(maxWidth: 560, alignment: .leading).frame(maxWidth: .infinity) }
                .safeAreaInset(edge: .bottom) { if let a = model.asked { buttons(a) } }
                .navigationTitle("Questions from your Mac")
                .toolbar { if model.isPaired { Menu("Settings", systemImage: "ellipsis.circle") { Button("Disconnect from Mac", systemImage: "trash", role: .destructive) { leaving = true } } } }
        }
        .sheet(isPresented: $scanning) { scanner }
        .confirmationDialog("Disconnect from your Mac?", isPresented: $leaving, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { model.unpair() }
        } message: { Text("You won’t be able to allow anything from this iPhone. Also click “Remove” in Settings on your Mac.") }
    }

    @ViewBuilder private var content: some View {
        if let a = model.asked {
            Label("Question from your Mac", systemImage: "desktopcomputer").font(.headline).foregroundStyle(.secondary)
            Text("Allow this?").font(.title2.bold())
            Text(verbatim: a.question.text).font(.body).lineSpacing(4).textSelection(.disabled)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            Text("Did you or your AI just ask for this? If you don’t recognize it, decline.").foregroundStyle(.secondary)
            HStack(spacing: 4) { Text("Time left"); Text(timerInterval: Date()...max(a.question.until, Date()), countsDown: true).monospacedDigit() }.foregroundStyle(.secondary)
        } else if model.isPaired {
            Label("Connected to your Mac", systemImage: "checkmark.circle.fill").font(.title2.bold())
            Text("No questions are waiting. When an AI tries to read a secret as text, it appears here.").foregroundStyle(.secondary)
            if !model.canNotify { Text("Notifications aren’t available. When your Mac asks something, open this app yourself.").foregroundStyle(.orange) }
        } else {
            Text("Answer your Mac’s questions on this iPhone").font(.title2.bold())
            VStack(alignment: .leading, spacing: 12) {
                Text("1. Open Gluon on your Mac and unlock it")
                Text("2. In Settings (⌘,), under “Phone”, click “Add a Phone”")
                Text("3. Use the button below to scan the QR code on your Mac")
            }
            Button { Task { scanning = await model.mayScan() } } label: { Label("Scan QR code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).tint(Color.fill).controlSize(.large).disabled(model.working)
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
            Button { Task { await model.answer(false, a) } } label: { Text("Decline").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
            Button { Task { await model.answer(true, a) } } label: { Label("Allow", systemImage: "faceid").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).tint(Color.fill)
        }
        .controlSize(.large).disabled(model.working).padding(20).background(.bar)
    }

    @ViewBuilder private var scanner: some View {
        if DataScannerViewController.isSupported {
            Scanner { code in
                scanning = false
                Task { await model.pair(code) }
            }.ignoresSafeArea()
        } else { ContentUnavailableView("This iPhone can’t scan codes", systemImage: "camera") }
    }
}

/// Reads one QR code.
struct Scanner: UIViewControllerRepresentable {
    let found: @MainActor (String) -> Void
    var failed: @MainActor () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(found, failed) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let c = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        c.delegate = context.coordinator
        context.coordinator.start(c)
        return c
    }
    func updateUIViewController(_ c: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ c: DataScannerViewController, coordinator: Coordinator) { coordinator.stop(c) }

    @MainActor final class Coordinator: DataScannerViewControllerDelegate {
        private var found: (@MainActor (String) -> Void)?
        private let failed: @MainActor () -> Void
        private var starting: Task<Void, Never>?
        init(_ found: @escaping @MainActor (String) -> Void, _ failed: @escaping @MainActor () -> Void) { (self.found, self.failed) = (found, failed) }

        /// It cannot start before it is on the screen, or while another app has the camera, so once is not enough.
        func start(_ c: DataScannerViewController) {
            starting = Task { [weak self, weak c] in
                for _ in 0..<25 {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, let c, !Task.isCancelled, found != nil else { return }
                    guard c.viewIfLoaded?.window != nil else { continue }
                    if c.isScanning { return }
                    try? c.startScanning()
                    if c.isScanning { return }
                }
                if let self, !Task.isCancelled { failed() }
            }
        }
        func stop(_ c: DataScannerViewController) {
            starting?.cancel()
            c.stopScanning()
        }
        func dataScanner(_ s: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) { failed() }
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
