import Foundation
import GluonCore
import Security

/// The owner's passkey for Gluon itself: the domain it belongs to, and where the box is that it opens.
/// See docs/adr/0016-passkey.md.
@MainActor package struct OwnPasskeys {
    package let domain: String
    let store: any BoxKeeping

    /// Nil without a domain. Then this build has no way to a passkey.
    package init?(_ domain: String?, _ store: any BoxKeeping) {
        guard let domain, !domain.isEmpty else { return nil }
        (self.domain, self.store) = (domain, store)
    }
}

/// Keeps one box. Only the passkey opens it, so what is in it is no secret, but without it the passkey opens nothing.
@MainActor package protocol BoxKeeping {
    func load() -> Data?
    func save(_ box: Data) throws
    func remove() throws
}

/// Where no other program can read it, and on this Mac only: it goes into no backup and to no other device.
@MainActor package struct BoxKeychain: BoxKeeping {
    private let group: String
    package init(group: String) { self.group = group }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "gluon-own-passkey", kSecAttrAccount: "box", kSecAttrAccessGroup: group,
         kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false]
    }
    package func load() -> Data? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess else { return nil }
        return found as? Data
    }
    package func save(_ box: Data) throws {
        try remove()
        let new: [CFString: Any] = [kSecValueData: box, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        guard SecItemAdd(item.merging(new) { $1 } as CFDictionary, nil) == errSecSuccess else { throw Failure.storage }
    }
    package func remove() throws {
        guard [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(item as CFDictionary)) else { throw Failure.storage }
    }
}
