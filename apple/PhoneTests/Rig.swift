import Foundation
import GluonCore
import XCTest

/// A place for a vault as on the phone, and a backup as from a Mac. Every secret here is made up.
class PhoneCase: XCTestCase {
    static let onMac = "correct horse battery staple"
    static let onPhone = "another long pass phrase 42"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private(set) var home: Home!
    private var places: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        home = Home(folder: place(), group: "")
        Latch.remove(home)
    }
    override func tearDown() async throws {
        Latch.remove(home)
        for p in places { try? FileManager.default.removeItem(at: p) }
        try await super.tearDown()
    }
    func place() -> URL {
        let p = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        places.append(p)
        return p
    }

    struct Entry {
        var kind = Kind.login
        var title: String
        var user = ""
        var secret = ""
        var site = ""
        var code = ""
        var notes = ""
        var shelf = Shelf()
    }
    static let usual = [
        Entry(title: "GitHub", user: "hanako@example.com", secret: "dummy-GitHub-1", site: "https://github.com", code: "JBSWY3DPEHPK3PXP", notes: "a made-up note"),
        Entry(title: "Example Bank", user: "hanako", secret: "dummy-Bank-2", site: "https://bank.example.com/login"),
        Entry(kind: .token, title: "Deploy Token", secret: "dummy-token-3"),
        Entry(kind: .note, title: "Wi-Fi", secret: "dummy-wifi-4"),
    ]

    func backup(_ entries: [Entry] = usual, passkeyAt site: String? = nil) throws -> URL {
        let mac = Home(folder: place(), group: "")
        try mac.prepare()
        var p = try Parts(try Raw.call(0, .open, [.text(mac.folder.path(percentEncoded: false)), .text("")]), 2)
        let handle = try p.number()
        defer { _ = try? Raw.call(handle, .close, []) }
        let vault = VaultClient(Direct(handle: handle))
        try vault.create(password: Self.onMac)
        let s = try vault.unlock(.password(Self.onMac))
        for e in entries {
            var new = Patch()
            (new.title, new.username, new.secret) = (e.title, e.user, e.secret)
            if !e.code.isEmpty { new.oneTimeCode = e.code }
            if !e.notes.isEmpty { new.notes = e.notes }
            if !e.site.isEmpty { new.sites = [Site(url: e.site)] }
            let id = try vault.add(s, request: UUID(), e.kind, new)
            if e.shelf != Shelf(), let there = try vault.items(s).first(where: { $0.id == id }) { try vault.arrange(s, there, e.shelf) }
        }
        if let site {
            _ = try Raw.call(handle, .passkeyCreate, [
                .number(s.number), .number(1), .text(site), .text("hanako@example.com"), .bytes(Data([7, 7])), .list([]), .list([.number(7)]), .list([]),
            ])
        }
        let folder = place()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Gluon.gluonbackup")
        _ = try Raw.call(handle, .backup, [.number(s.number), .text(file.path(percentEncoded: false)), .number(1), .text(Self.onMac)])
        return file
    }

    /// Long enough for the slow work on a password, on a busy Mac.
    @nonobjc @MainActor func wait(_ what: String, until: () -> Bool) async throws {
        for _ in 0..<600 {
            if until() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("still not: \(what)")
        throw CancellationError()
    }
}
