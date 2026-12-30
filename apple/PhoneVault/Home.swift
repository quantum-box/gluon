import Foundation
import Security

/// Where the vault of this phone is. The app and its extension share it, and no other program can reach it.
struct Home: Sendable {
    let folder: URL
    /// The keychain group with the notes on the latest state of the vault. Empty only in the simulator, where they
    /// are files.
    let group: String

    /// Nil if the app was signed without the rights it needs.
    static var shared: Home? {
        #if targetEnvironment(simulator)
        let base = URL.applicationSupportDirectory
        #else
        guard let id = Bundle.main.object(forInfoDictionaryKey: "gluonGroup") as? String,
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group." + id) else { return nil }
        #endif
        return Home(folder: base.appending(path: "vault", directoryHint: .isDirectory), group: keychain)
    }
    private static var keychain: String {
        #if targetEnvironment(simulator)
        ""
        #else
        Bundle.main.object(forInfoDictionaryKey: "gluonKeychain") as? String ?? ""
        #endif
    }

    /// Unreadable while the phone is locked, and in no backup of the phone: that would put what a password opens on
    /// somebody's server.
    func prepare() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: folder.path(percentEncoded: false))
        var (f, v) = (folder, URLResourceValues())
        v.isExcludedFromBackup = true
        try f.setResourceValues(v)
    }

    func drop(_ place: Data) {
        let name = place.map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.removeItem(at: folder.appending(path: "vaults").appending(path: name))
    }

    /// The vault, and the notes on it. Only for a vault that is closed.
    func removeAll() throws {
        Latch.remove(self)
        if !group.isEmpty {
            let notes: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "gluon-checkpoint", kSecAttrAccessGroup: group, kSecAttrSynchronizable: false]
            let done = SecItemDelete(notes as CFDictionary)
            guard done == errSecSuccess || done == errSecItemNotFound else { throw CocoaError(.fileWriteUnknown) }
        }
        if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) { try FileManager.default.removeItem(at: folder) }
    }
}
