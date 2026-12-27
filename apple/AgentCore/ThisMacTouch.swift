import CryptoKit
import LocalAuthentication
import Security

@MainActor package struct ThisMacTouch: Touch {
    package init() {}

    package var fingers: Data? {
        let c = LAContext()
        var why: NSError?
        guard c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &why) else {
            return why?.domain == LAError.errorDomain && why?.code == LAError.biometryNotEnrolled.rawValue ? Data() : nil
        }
        return c.domainState.biometry.stateHash
    }

    package func makeKey() throws -> (key: Data, lock: P256.KeyAgreement.PublicKey) {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: try access())
        return (key.dataRepresentation, key.publicKey)
    }

    package func prompt() -> any Prompt { MacPrompt() }
}

private func access() throws -> SecAccessControl {
    var error: Unmanaged<CFError>?
    guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &error)
    else { throw error!.takeRetainedValue() }
    return a
}

@MainActor final class MacPrompt: Prompt {
    private let context = LAContext()
    private var picker: Picker?
    private var over = false
    private let showing: Bool

    /// Tests ask without a window on the owner's screen. Nobody can answer then.
    init(showing: Bool = true) {
        self.showing = showing
        context.touchIDAuthenticationAllowableReuseDuration = 0
    }

    func confirm(_ text: String) async throws {
        try await answer { context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: text, reply: $0) }
    }

    func agree(_ key: Data, with partner: P256.KeyAgreement.PublicKey, _ text: String) async throws -> SharedSecret {
        context.localizedFallbackTitle = "" // a Mac password must not open the vault
        let access = try access()
        try await answer { context.evaluateAccessControl(access, operation: .useKeyKeyExchange, localizedReason: text, reply: $0) }
        // The same context, so the enclave does not ask a second time.
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: key, authenticationContext: context)
            .sharedSecretFromKeyAgreement(with: partner)
    }

    func choose(_ text: String, from names: [String]) async throws -> Int {
        guard !over else { throw PromptEnd.withdrawn }
        let p = Picker(text, names)
        picker = p
        return try await p.ask(show: showing)
    }

    func cancel() {
        over = true
        context.invalidate()
        picker?.end(.failure(PromptEnd.withdrawn))
    }

    private func answer(_ ask: (@escaping @Sendable (Bool, (any Error)?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            ask { yes, error in
                if yes { return c.resume() }
                let end: PromptEnd = switch (error as? LAError)?.code {
                case .userCancel, .userFallback: .cancelled
                case .appCancel, .systemCancel, .invalidContext: .withdrawn
                default: .failed
                }
                c.resume(throwing: end)
            }
        }
    }
}
