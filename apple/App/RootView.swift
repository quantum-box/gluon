import AppKit
import GluonCore
import SwiftUI

/// The whole window: the notice, and one screen for each state of the vault.
struct RootView: View {
    @Bindable var model: AppModel
    let setup: AgentSetup
    var runout: Runout?
    var openSettings: (SettingsTab) -> Void = { _ in }
    @State private var room: CGFloat = 600
    /// Closed by the owner, until the next start.
    @State private var toldRunout = false
    /// Looked at again when the owner comes back: the window may stay for weeks.
    @State private var now = Date.now

    var body: some View {
        VStack(spacing: 0) {
            TrialNotice()
            if let runout, runout.isNear(now), !toldRunout {
                Banner(symbol: "exclamationmark.triangle", text: runout.warning) {
                    Button(L("Open Settings…")) { openSettings(.general) }
                    Button(L("Close")) { toldRunout = true }
                }
            }
            // Every screen that holds something typed or shown is a new one after a lock.
            screen.id(model.locks).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .styled(.body)
        .environment(\.room, room)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { room = $0 }
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: setup.step) {
            await model.follow(setup)
            await setup.waitForApproval()
        }
        .task(id: model.wantsSettings) {
            guard model.wantsSettings else { return }
            model.wantsSettings = false
            openSettings(.general)
        }
        .onChange(of: model.losses) { Task { await model.reconnect(setup) } }
        .onChange(of: model.locks) { hideSheets() }
        .onChange(of: model.phase) { old, new in
            guard old == .open else { return }
            if case .unavailable(let why) = new { announce(why) } else { announce(L("Gluon is locked now")) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in model.left() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            now = .now
            model.cameBack()
        }
    }

    @ViewBuilder private var screen: some View {
        if model.reconnecting || setup.trying && setup.step != .ready { waiting } else {
            switch setup.step {
            case .looking: waiting
            case .refusedByMac: NotAllowedPage(setup: setup)
            case .trouble(let why): unreachable(why)
            case .explain where !setup.worked: waiting // it is being registered
            case .explain, .misplaced, .approval: if let job = model.job { page(job) } else { NotAllowedPage(setup: setup) }
            case .ready: if let job = model.job { page(job) } else { vault }
            }
        }
    }

    @ViewBuilder private var vault: some View {
        switch model.phase {
        case .open: VaultView(model: model, openSettings: openSettings)
        case .locked where model.refused == nil: LockView(model: model)
        case .locked, .needsRescue: noticed { StoppedPage(model: model) }
        case .unavailable: unreachable(model.trouble ?? .badRequest)
        case .starting, .new: waiting
        }
    }

    private func page(_ job: Job) -> some View {
        // Beside a new code, a notice about the last one would seem to speak of this one.
        noticed(job.kind == .firstRun && job.page != .save) { JobView(model: model, job: job, setup: setup).id(ObjectIdentifier(job)) }
    }
    private func noticed(_ yes: Bool = true, _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            if yes { NoticeBanner(model: model) }
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    private func unreachable(_ why: Failure) -> some View {
        UnreachablePage(why: why, setup: setup) { Task { await model.start() } } again: { Task { await model.reconnect(setup, again: true) } }
    }
    private var waiting: some View {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.page).accessibilityLabel(L("Getting ready"))
    }
}

extension View {
    /// The owner's text size, and a window that is large enough for it.
    func roomFor(_ size: TextSize) -> some View {
        // The title bar is not part of the contents.
        environment(\.zoom, size.zoom).frame(minWidth: size.least.width, minHeight: size.least.height - 52)
    }
}

/// What happened to the keys, where the lock screen is not there to say it.
struct NoticeBanner: View {
    let model: AppModel
    var body: some View {
        if let notice = model.notice { Banner(symbol: "info.circle", text: notice, warns: false) { Button(L("Close")) { model.notice = nil } } }
    }
}
