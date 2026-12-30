import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Opens the vault with a face or a finger, after the password has opened it once. On a Mac the agent keeps this in
/// memory. A phone ends its programs at any time, so here it is in the keychain, and what opens it is a key that never
/// leaves the Secure Enclave and works only for the faces and fingers that are registered now.
struct Latch: Codable {
    static let life: TimeInterval = 14 * 24 * 60 * 60
    static let failuresAllowed = 5
    enum Shut: Error { case over, cancelled, failed }

    private let key: Data
    private let partner: Data
    private let sealed: Data
    private let box: Data
    private let since: Date
    private var failures = 0

    init(_ k: PhoneVault.Kept, now: Date = Date()) throws {
        let (stored, lock) = try Lock.make()
        let once = P256.KeyAgreement.PrivateKey() // dropped here, so only the enclave can open it again
        guard let sealed = try AES.GCM.seal(k.secret, using: Self.wrapping(try once.sharedSecretFromKeyAgreement(with: lock))).combined else { throw Shut.failed }
        (key, partner, self.sealed, box, since) = (stored, once.publicKey.x963Representation, sealed, k.box, now)
    }

    /// Also over if the clock was turned back.
    func isOver(now: Date = Date()) -> Bool { failures >= Self.failuresAllowed || now < since || now.timeIntervalSince(since) > Self.life }

    /// Asks the owner.
    func open(_ reason: String) async throws -> PhoneVault.Kept {
        let shared = try await Lock.agree(key, with: try P256.KeyAgreement.PublicKey(x963Representation: partner), reason)
        do { return .init(secret: try AES.GCM.open(try AES.GCM.SealedBox(combined: sealed), using: Self.wrapping(shared)), box: box) } catch { throw Shut.over }
    }

    private static func wrapping(_ shared: SharedSecret) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("gluon phone unlock".utf8), outputByteCount: 32)
    }

    // MARK: Where it is

    private static func item(_ home: Home) -> [CFString: Any] {
        var i: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "gluon-latch", kSecAttrAccount: "vault", kSecAttrSynchronizable: false]
        if !home.group.isEmpty { i[kSecAttrAccessGroup] = home.group }
        return i
    }
    /// Nil if there is none that still works. An old one is thrown away.
    static func load(_ home: Home) -> Latch? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(item(home).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let d = found as? Data else { return nil }
        guard let l = try? JSONDecoder().decode(Latch.self, from: d), !l.isOver() else {
            remove(home)
            return nil
        }
        return l
    }
    func save(_ home: Home) throws {
        Self.remove(home)
        let new: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(self), kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemAdd(Self.item(home).merging(new) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    static func remove(_ home: Home) { SecItemDelete(item(home) as CFDictionary) }
    func countFailure(_ home: Home) {
        var next = self
        next.failures += 1
        try? next.save(home)
    }
}

/// The key in the enclave.
private enum Lock {
    #if targetEnvironment(simulator)
    // No face and no enclave to rely on. Nothing here is in the app for a phone.
    static func make() throws -> (Data, P256.KeyAgreement.PublicKey) {
        let k = P256.KeyAgreement.PrivateKey()
        return (k.rawRepresentation, k.publicKey)
    }
    static func agree(_ key: Data, with partner: P256.KeyAgreement.PublicKey, _ reason: String) async throws -> SharedSecret {
        try P256.KeyAgreement.PrivateKey(rawRepresentation: key).sharedSecretFromKeyAgreement(with: partner)
    }
    #else
    static func make() throws -> (Data, P256.KeyAgreement.PublicKey) {
        let k = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: try access())
        return (k.dataRepresentation, k.publicKey)
    }
    static func agree(_ key: Data, with partner: P256.KeyAgreement.PublicKey, _ reason: String) async throws -> SharedSecret {
        let context = LAContext()
        context.localizedFallbackTitle = "" // the passcode does not count
        do {
            _ = try await context.evaluateAccessControl(try access(), operation: .useKeyKeyExchange, localizedReason: reason)
        } catch let e as LAError {
            switch e.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback, .notInteractive: throw Latch.Shut.cancelled
            default: throw Latch.Shut.failed
            }
        }
        // The same context, so the enclave does not ask again. It refuses once another face or finger was registered.
        do {
            return try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: key, authenticationContext: context).sharedSecretFromKeyAgreement(with: partner)
        } catch { throw Latch.Shut.over }
    }
    private static func access() throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &error)
        else { throw error!.takeRetainedValue() }
        return a
    }
    #endif
}
