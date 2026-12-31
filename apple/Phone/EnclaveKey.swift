import CryptoKit
import Foundation
import GluonPhoneLink
import LocalAuthentication
import Security

/// Never leaves the Secure Enclave, and works only for the faces or fingers that are registered now.
struct EnclaveKey: PhoneKey {
    /// Means something only to the enclave of this phone.
    let stored: Data
    let publicKey: P256.KeyAgreement.PublicKey

    init() throws {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: try Self.access())
        (stored, publicKey) = (key.dataRepresentation, key.publicKey)
    }
    init(stored: Data) throws {
        (self.stored, publicKey) = (stored, try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: stored).publicKey)
    }

    func agree(with partners: [P256.KeyAgreement.PublicKey]) async throws -> [SharedSecret] {
        let context = LAContext()
        context.localizedFallbackTitle = "" // the passcode does not count
        _ = try await context.evaluateAccessControl(try Self.access(), operation: .useKeyKeyExchange, localizedReason: String(localized: "Say yes to your Mac’s question"))
        // The same context, so the enclave does not ask again.
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: stored, authenticationContext: context)
        return try partners.map { try key.sharedSecretFromKeyAgreement(with: $0) }
    }

    private static func access() throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &error)
        else { throw error!.takeRetainedValue() }
        return a
    }
}

/// What the phone remembers about its Mac.
struct Bond: Codable {
    let pair: Pair
    let key: Data
    /// The Mac's owner has not said yes, as far as this phone knows.
    var waits: Bool? = nil

    private static var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "gluon-mac", kSecAttrAccount: "mac", kSecAttrSynchronizable: false]
    }
    static func load() -> Bond? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let d = found as? Data else { return nil }
        return try? JSONDecoder().decode(Bond.self, from: d)
    }
    func save() throws {
        Self.remove()
        let new: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(self), kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        guard SecItemAdd(Self.item.merging(new) { $1 } as CFDictionary, nil) == errSecSuccess else { throw CocoaError(.fileWriteUnknown) }
    }
    static func remove() { SecItemDelete(item as CFDictionary) }
}
