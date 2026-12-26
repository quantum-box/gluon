import GluonCore
import SwiftUI

@main
struct GluonApp: App {
    @State private var model: AppModel
    private let autoLock: AutoLock

    init() {
        let folder = URL.applicationSupportDirectory.appending(path: "com.quantum-box.gluon-dev/vault", directoryHint: .notDirectory)
        let model = AppModel(folder: folder, clipboard: SystemClipboard())
        _model = State(initialValue: model)
        autoLock = AutoLock(model, ThisMac())
    }

    var body: some Scene {
        Window("Gluon", id: "main") {
            RootView(model: model)
                .frame(minWidth: 760, minHeight: 480)
                .task { await model.start() }
                .task { await autoLock.run() }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("保管庫") {
                Button("今すぐロック") { model.lock() }
                    .keyboardShortcut("l")
                    .disabled(model.phase != .open)
            }
        }
    }
}

struct RootView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Text("ダミー専用。本物のパスワードは入れないでください")
                .font(.callout.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(.yellow.opacity(0.35))
            Group {
                switch model.phase {
                case .starting: ProgressView()
                case .new: SetupView(model: model)
                case .locked: UnlockView(model: model)
                case .open: VaultView(model: model)
                case .needsRescue:
                    Stopped(title: "保管庫か、その控えが見つかりません", detail: "差し替えられたか、消えた可能性があります。新しく作り直すと元に戻せないため、ここで止めています。バックアップがあれば、消さずに残してください。") { await model.start() }
                case .unavailable(let why):
                    Stopped(title: "今は保管庫を使えません", detail: why) { await model.start() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .alert("お知らせ", isPresented: Binding { model.notice != nil } set: { if !$0 { model.notice = nil } }) {
            Button("OK") {}
        } message: {
            Text(model.notice ?? "")
        }
    }
}

private struct Stopped: View {
    let title: String
    let detail: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.shield")
        } description: {
            Text(detail)
        } actions: {
            Button("もう一度確かめる") { Task { await retry() } }
        }
    }
}

/// Runs one action at a time and keeps its error next to the button that caused it.
@MainActor @Observable
final class Attempt {
    var error: String?
    private(set) var running = false

    func callAsFunction(_ work: @escaping @MainActor () async throws -> Void) {
        guard !running else { return }
        (running, error) = (true, nil)
        Task {
            do { try await work() } catch { self.error = AppModel.describe(error) }
            running = false
        }
    }
}

struct AttemptStatus: View {
    let attempt: Attempt

    var body: some View {
        if let error = attempt.error {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else if attempt.running {
            ProgressView().controlSize(.small)
        }
    }
}
