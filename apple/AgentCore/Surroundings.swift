import AppKit

/// What the Mac tells us about whether the owner is still there.
@MainActor package protocol Surroundings {
    /// Calls back when the Mac sleeps, locks, switches user or shuts down.
    func onLeaving(_ act: @escaping @MainActor () -> Void)
    /// Also true while another user has the screen. Nil if the Mac does not say.
    var screenLocked: Bool? { get }
    var idle: Duration? { get }
}

@MainActor package final class ThisMac: Surroundings {
    private let workspace, everywhere, own: NotificationCenter

    package init(
        workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
        everywhere: NotificationCenter = DistributedNotificationCenter.default(), own: NotificationCenter = .default
    ) {
        (self.workspace, self.everywhere, self.own) = (workspace, everywhere, own)
    }

    package func onLeaving(_ act: @escaping @MainActor () -> Void) {
        // Delivered on the main thread before the system goes on.
        let run: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated(act) }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willPowerOffNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main, using: run)
        }
        everywhere.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: run)
        own.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main, using: run)
    }

    package var screenLocked: Bool? {
        guard let s = CGSessionCopyCurrentDictionary() as? [String: Any], let here = s["kCGSSessionOnConsoleKey"] as? Bool else { return nil }
        return !here || s["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
    package var idle: Duration? {
        let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        return s.isFinite && s >= 0 ? .seconds(s) : nil
    }
}
