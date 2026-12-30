import Carbon.HIToolbox
import GluonCore

/// Tells when the owner presses the keys for the search, whatever app is in front.
@MainActor package protocol KeyWatch: AnyObject {
    func watch(_ key: QuickKey, _ pressed: @escaping @MainActor () -> Void)
}

/// macOS gives us these keys alone and no others, so this needs no permission and hears nothing else. If
/// another app has them already, both may hear them.
@MainActor package final class SystemKeys: KeyWatch {
    private var key = QuickKey.off
    private var pressed: @MainActor () -> Void = {}
    private var registered: EventHotKeyRef?
    private var handler: EventHandlerRef?
    package init() {}

    package func watch(_ key: QuickKey, _ pressed: @escaping @MainActor () -> Void) {
        self.pressed = pressed
        guard key != self.key else { return }
        if let registered { UnregisterEventHotKey(registered) }
        (self.key, registered) = (key, nil)
        guard let held = Self.held(key) else { return }
        listen()
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(held), EventHotKeyID(signature: 0x474C_554E, id: 1), GetApplicationEventTarget(), 0, &registered)
    }

    private static func held(_ key: QuickKey) -> Int? {
        switch key {
        case .off: nil
        case .own: shiftKey | optionKey
        case .like1Password: shiftKey | cmdKey
        }
    }

    /// Once. The agent keeps this for as long as it runs.
    private func listen() {
        guard handler == nil else { return }
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
            guard let me else { return OSStatus(eventNotHandledErr) }
            nonisolated(unsafe) let it = me
            // macOS calls this from the main run loop.
            MainActor.assumeIsolated { Unmanaged<SystemKeys>.fromOpaque(it).takeUnretainedValue().pressed() }
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}
