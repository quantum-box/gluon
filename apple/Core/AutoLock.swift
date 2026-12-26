import AppKit

/// What the Mac tells us about whether the owner is still there.
@MainActor public protocol Surroundings {
    /// Calls back when the Mac sleeps, locks, switches user or shuts down.
    func onLeaving(_ act: @escaping @MainActor () -> Void)
    var screenLocked: Bool { get }
    var idle: Duration { get }
    /// Must go on during sleep and must not be adjustable.
    var now: ContinuousClock.Instant { get }
}

@MainActor public final class AutoLock {
    public static let idleLimit = Duration.seconds(10 * 60)
    public static let openLimit = Duration.seconds(8 * 60 * 60)

    private let model: AppModel
    private let around: any Surroundings

    public init(_ model: AppModel, _ around: any Surroundings) {
        (self.model, self.around) = (model, around)
        around.onLeaving { model.lock(waiting: true) }
    }

    /// Also catches a missed notification.
    public func check() {
        guard model.unlockedAt != nil || model.examined else { return }
        let tooLong = model.unlockedAt.map { around.now - $0 >= Self.openLimit } ?? false
        if around.screenLocked || around.idle >= Self.idleLimit || tooLong { model.lock() }
    }

    public func run() async {
        while !Task.isCancelled {
            check()
            try? await Task.sleep(for: .seconds(5))
        }
    }
}

@MainActor public final class ThisMac: Surroundings {
    public init() {}

    public func onLeaving(_ act: @escaping @MainActor () -> Void) {
        // Delivered on the main thread before the system goes on.
        let run: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated(act) }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willPowerOffNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main, using: run)
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: run)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main, using: run)
    }

    public var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
    public var idle: Duration {
        .seconds(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!))
    }
    public var now: ContinuousClock.Instant { .now }
}
