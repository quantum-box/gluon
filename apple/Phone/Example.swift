#if targetEnvironment(simulator)
import CryptoKit
import Foundation
import GluonPhoneLink

actor Example: Mailbox {
    private var letters: [Place: Data] = [:]
    func put(_ letter: Data, at place: Place) { letters[place] = letter }
    func take(at place: Place) -> Data? { letters[place] }
    func remove(at place: Place) { letters[place] = nil }

    struct Key: PhoneKey {
        private let key = P256.KeyAgreement.PrivateKey()
        var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
        func agree(with partners: [P256.KeyAgreement.PublicKey]) async throws -> [SharedSecret] { try partners.map { try key.sharedSecretFromKeyAgreement(with: $0) } }
    }
}
#endif
