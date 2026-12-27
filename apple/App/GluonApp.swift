import GluonCore
import SwiftUI

@main
struct GluonApp: App {
    @State private var model: AppModel
    @State private var setup: AgentSetup

    init() {
        let agent = XPCTransport()
        _model = State(initialValue: AppModel(agent))
        _setup = State(initialValue: AgentSetup(
            MacRegistration(), signed: AgentSetup.isSigned, placed: Bundle.main.bundlePath.hasPrefix("/Applications/"),
            greet: { try agent.greet() }))
    }

    var body: some Scene {
        Window("Gluon", id: "main") {
            RootView(model: model, setup: setup)
                .frame(minWidth: 760, minHeight: 480)
                .unrecorded()
                .task { await setup.look() }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("保管庫") {
                Button("今すぐロック") { model.lock() }
                    .keyboardShortcut("l")
                    // In every phase: locking twice does no harm, but a vault that nobody can lock would.
                    .disabled(setup.step != .ready)
            }
        }
    }
}

struct RootView: View {
    @Bindable var model: AppModel
    let setup: AgentSetup

    var body: some View {
        VStack(spacing: 0) {
            Text("ダミー専用。本物のパスワードは入れないでください")
                .font(.callout.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(.yellow.opacity(0.35))
            Group {
                if setup.step != .ready { AgentSetupView(setup: setup) } else {
                    switch model.phase {
                    case .starting: ProgressView()
                    case .new: SetupView(model: model)
                    case .locked: UnlockView(model: model)
                    case .open: VaultView(model: model)
                    case .needsRescue: RescueView(model: model).id(model.locks)
                    case .unavailable(let why):
                        Stopped(title: "今は保管庫を使えません", detail: why) { again in
                            if again { await setup.registerAgain() } else { await setup.look() }
                            if setup.step == .ready { await model.start() }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: setup.step == .ready) { if setup.step == .ready { await model.start() } }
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
    let retry: (_ registeringAgain: Bool) async -> Void
    @State private var working = false

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "exclamationmark.shield")
        } description: {
            Text(detail)
            Text("何度確かめても同じなら、本体を登録し直してください。保管庫の中身は消えません。")
        } actions: {
            HStack {
                Button("もう一度確かめる") { act(false) }
                Button("本体を登録し直す") { act(true) }
            }
            .disabled(working)
            if working { ProgressView().controlSize(.small) }
        }
    }

    private func act(_ registeringAgain: Bool) {
        working = true
        Task {
            await retry(registeringAgain)
            working = false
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
