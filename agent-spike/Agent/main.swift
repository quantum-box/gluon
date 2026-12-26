import AppKit
import CryptoKit
import LocalAuthentication
import Security

/// The secret opened by Touch ID, sealed for a key that never leaves the Secure Enclave. Memory only.
struct Sealed {
    let key: Data, partner: Data, box: Data, expected: SHA256Digest
}

final class Agent: NSObject, NSXPCListenerDelegate, Check {
    private let queue = DispatchQueue(label: "check")
    private var sealed: Sealed?

    func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: Check.self)
        c.exportedObject = self
        c.activate()
        return true
    }

    func hello(_ reply: @escaping (String) -> Void) { reply("OK 本体とつながりました") }

    func keychain(_ reply: @escaping (String) -> Void) {
        let value = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: "\(team).com.quantum-box.gluon-dev.agent",
            kSecAttrService as String: "gluon-check", kSecAttrAccount as String: "dummy",
        ]
        SecItemDelete(base as CFDictionary)
        let added = SecItemAdd(base.merging([
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        var found: CFTypeRef?
        let read = SecItemCopyMatching(base.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &found)
        let removed = SecItemDelete(base as CFDictionary)
        let gone = SecItemCopyMatching(base as CFDictionary, nil)
        let ok = added == errSecSuccess && read == errSecSuccess && found as? Data == value && removed == errSecSuccess && gone == errSecItemNotFound
        reply("\(ok ? "OK" : "NG") キーチェーン add=\(added) read=\(read) delete=\(removed) after=\(gone)")
    }

    private func access() throws -> SecAccessControl {
        var e: Unmanaged<CFError>?
        guard let a = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], &e) else { throw e!.takeRetainedValue() }
        return a
    }
    private func wrapKey(_ s: SharedSecret) -> SymmetricKey {
        s.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("gluon-check".utf8), outputByteCount: 32)
    }

    func enroll(_ reply: @escaping (String) -> Void) {
        queue.async { [self] in
            do {
                let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access())
                let once = P256.KeyAgreement.PrivateKey()
                let box = try AES.GCM.seal(secret, using: wrapKey(once.sharedSecretFromKeyAgreement(with: key.publicKey)))
                sealed = Sealed(key: key.dataRepresentation, partner: once.publicKey.rawRepresentation, box: box.combined!, expected: SHA256.hash(data: secret))
                reply("OK Secure Enclaveの鍵で封をしました（ここでは指紋は出ないはず）")
            } catch { reply("NG 登録: \(error)") }
        }
    }

    func unlock(_ purpose: String, _ reply: @escaping (String) -> Void) {
        queue.async { [self] in
            guard let s = sealed else { return reply("NG 先にアプリで「2」を押してください") }
            let context = LAContext()
            context.touchIDAuthenticationAllowableReuseDuration = 0
            context.localizedFallbackTitle = ""
            let wait = DispatchSemaphore(value: 0)
            var failure: Error?
            do {
                context.evaluateAccessControl(try access(), operation: .useKeyKeyExchange, localizedReason: purpose) { _, e in
                    failure = e
                    wait.signal()
                }
                wait.wait()
                if let failure { throw failure }
                let shown = Date()
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: s.key, authenticationContext: context)
                let shared = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(rawRepresentation: s.partner))
                let secret = try AES.GCM.open(AES.GCM.SealedBox(combined: s.box), using: wrapKey(shared))
                // A second prompt would show up here as a long wait.
                let ms = Int(Date().timeIntervalSince(shown) * 1000)
                reply("\(SHA256.hash(data: secret) == s.expected ? "OK" : "NG") Touch IDで開きました（指紋の後 \(ms)ms）")
            } catch { reply("NG Touch ID: \(error.localizedDescription)") }
            context.invalidate()
        }
    }
}

let agent = Agent()
let listener = NSXPCListener(machServiceName: service)
listener.setConnectionCodeSigningRequirement(requirement(["com.quantum-box.gluon-dev", "com.quantum-box.gluon-dev.autofill"]))
listener.delegate = agent
listener.activate()
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
