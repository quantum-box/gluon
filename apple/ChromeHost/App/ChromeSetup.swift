import Foundation

/// Tells Chrome where our host is. For the app, and only after the owner has clicked: it changes a folder
/// of another program. Neither the host nor the agent uses it.
public struct ChromeSetup: Sendable {
    public enum Trouble: Error { case noChrome, noHost }

    private static let name = "com.quantum_box.gluon_dev"
    private let host: URL
    /// For the owner to load into Chrome.
    public let extensionFolder: URL
    private let chrome: URL
    private var folder: URL { chrome.appending(path: "NativeMessagingHosts", directoryHint: .isDirectory) }
    public var file: URL { folder.appending(path: "\(Self.name).json") }

    /// `app` must already be where it stays, because Chrome keeps the full path.
    public init(app: URL, chrome: URL = .applicationSupportDirectory.appending(path: "Google/Chrome", directoryHint: .isDirectory)) {
        (host, self.chrome) = (app.appending(path: "Contents/Helpers/gluon-chrome-host"), chrome)
        extensionFolder = app.appending(path: "Contents/Resources/ChromeExtension", directoryHint: .isDirectory)
    }

    /// What `install` writes, for the owner to read first.
    public var contents: String { (try? manifest()).map { String(decoding: $0, as: UTF8.self) } ?? "" }
    /// What is there now, whoever wrote it.
    public var present: String? { (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } }

    /// False also if the file names a host in another place.
    public var isInstalled: Bool { (try? Data(contentsOf: file)).map { $0 == (try? manifest()) } ?? false }

    public func install() throws {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: chrome.path, isDirectory: &isFolder), isFolder.boolValue else { throw Trouble.noChrome }
        guard FileManager.default.isExecutableFile(atPath: host.path) else { throw Trouble.noHost }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try manifest().write(to: file, options: .atomic)
    }

    public func remove() throws {
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
    }

    private struct Manifest: Encodable {
        let name, description, path, type: String
        let allowed_origins: [String]
    }
    private func manifest() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(Manifest(
            name: Self.name, description: "Gluon Dev", path: host.path, type: "stdio",
            allowed_origins: ["chrome-extension://pncglncehonaijjdkgdmelnngjejmcgk/"]))
    }
}
