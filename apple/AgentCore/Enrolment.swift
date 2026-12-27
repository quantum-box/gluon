import CryptoKit
import Foundation
import GluonCore

/// The secret that opens the vault by Touch ID, sealed for a key that never leaves the Secure Enclave.
/// Only in memory, so it is gone when the agent or the Mac restarts.
struct Enrolment {
    static let life = Duration.seconds(14 * 24 * 60 * 60)
    static let failuresAllowed = 5

    private let key: Data
    private let partner: P256.KeyAgreement.PublicKey
    private let box: AES.GCM.SealedBox
    private let fingers: Data
    private let since: ContinuousClock.Instant
    private var failures = 0

    /// The key made here for one agreement is dropped, so only the enclave can open the box again.
    @MainActor init(_ secret: Data, _ touch: any Touch, now: ContinuousClock.Instant) throws {
        guard let fingers = touch.fingers, !fingers.isEmpty else { throw PromptEnd.failed }
        let (key, lock) = try touch.makeKey()
        let once = P256.KeyAgreement.PrivateKey()
        box = try AES.GCM.seal(secret, using: Self.wrapping(try once.sharedSecretFromKeyAgreement(with: lock)))
        (self.key, partner, self.fingers, since) = (key, once.publicKey, fingers, now)
    }

    enum State { case good, notNow, over }

    @MainActor func state(_ touch: any Touch, now: ContinuousClock.Instant) -> State {
        guard failures < Self.failuresAllowed, now - since < Self.life else { return .over }
        // A sensor that is away for a moment says nothing about the fingers.
        guard let seen = touch.fingers else { return .notNow }
        return seen == fingers ? .good : .over
    }

    mutating func countFailure() { failures += 1 }

    @MainActor func open(_ prompt: any Prompt, _ text: String) async throws -> Data {
        try AES.GCM.open(box, using: Self.wrapping(try await prompt.agree(key, with: partner, text)))
    }

    private static func wrapping(_ shared: SharedSecret) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("gluon touch id unlock".utf8), outputByteCount: 32)
    }
}
