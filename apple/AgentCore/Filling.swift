import Foundation
import GluonCore

/// What a program that fills in pages asks for. Only the vault reads the page.
struct Filling: Sendable {
    let wanted: Wanted
    private(set) var item: Data?
    /// macOS found the page for a name it had from us, and does not tell which one it is.
    let suggested: Bool
    private let page: [Value]
    /// The page of another site that holds this one.
    private let outer: Value?

    init(_ m: Message, _ op: FillOp, from program: Program) throws {
        try m.expect(op == .fill ? 4 : 3)
        guard let wanted = Wanted(rawValue: try m.number(0)) else { throw BadMessage() }
        self.wanted = wanted
        suggested = try m.number(1) == 3
        let embedded = try m.number(1) == 4 ? try m.list(2) : nil
        try embedded?.expect(2)
        page = [.number(suggested || embedded != nil ? 1 : try m.number(1)), try embedded?.value(0) ?? m.value(2)]
        outer = try embedded?.value(1)
        let named = op == .fill ? try m.list(3) : nil
        item = try named.flatMap { $0.count == 0 ? nil : try $0.data(0) }
        if let named, named.count > 1 { throw BadMessage() }
        guard !suggested || item != nil else { throw BadMessage() }
        // In Safari, macOS fills in logins and codes, and asks the other extension for them.
        guard program != .safari || wanted.isOfNoSite || wanted == .password && op == .find else { throw BadMessage() }
        // macOS never asks its extension for these.
        guard program != .autofill || !wanted.isOfNoSite else { throw BadMessage() }
        // An extension beside the page always knows the address. And it has never seen an item that it could name.
        let beside = [.chromeHost, .safari].contains(program)
        if beside, try ![1, 4].contains(m.number(1)) || item != nil { throw BadMessage() }
        guard embedded == nil || beside && op == .fill else { throw BadMessage() }
    }

    /// For what the owner chose in Gluon's own window.
    func naming(_ chosen: Data) -> Filling {
        var f = self
        f.item = chosen
        return f
    }

    /// The page as the owner is shown it, read by the same code that compares it with the items.
    func origin() throws -> Page {
        let (o, known) = try Self.read(page)
        return Page(origin: o, addressKnown: known && !suggested, suggested: suggested, outer: try outer.map { try Self.read([.number(1), $0]).origin })
    }
    private static func read(_ page: [Value]) throws -> (origin: String, known: Bool) {
        let r = try Message(try RustVault().call(0, .pageOrigin, try Message(list: page)))
        let origin = try r.list(0)
        guard origin.count == 1, case .text(let o) = try origin.value(0) else { throw Failure.badPage }
        return (o, try r.number(1) == 1)
    }

    func request(_ session: UInt64) throws -> Message { try Message(list: [.number(session), .number(wanted.rawValue)] + page) }
    func request(_ session: UInt64, _ c: Candidate, at time: UInt64) throws -> Message {
        try Message(list: [.number(session), .number(wanted.rawValue)] + page + [.bytes(c.id), .bytes(c.revision), .number(time)])
    }
}

/// What the owner typed in the browser and may want to keep.
struct Saving: Sendable {
    static let longestName = 256, longestPassword = 512
    let filling: Filling
    let username: String
    let password: String

    init(_ m: Message) throws {
        try m.expect(4)
        // The browser always knows the address, and only a password is typed there to be kept.
        filling = try Filling(try .init(list: [.number(Wanted.password.rawValue), try m.value(0), try m.value(1)]), .find, from: .chromeHost)
        (username, password) = (try m.text(2), try m.text(3))
        guard !password.isEmpty, password.count <= Self.longestPassword, username.count <= Self.longestName else { throw BadMessage() }
    }

    /// The items that this may be a new password for. Without a name it could be any of them.
    func meant(_ found: [Candidate]) -> [Candidate] {
        username.isEmpty ? found : found.filter { $0.username.caseInsensitiveCompare(username) == .orderedSame }
    }

    func add(_ session: UInt64, at page: Page) -> Message {
        var p = Patch()
        let host = URL(string: page.origin)?.host() ?? page.origin
        (p.title, p.username, p.secret, p.sites) = (host, username, password, [Site(url: page.origin)])
        return .of(.number(session), .bytes(UUID().data), .number(Kind.login.rawValue), p.value)
    }
    func replace(_ session: UInt64, _ c: Candidate) -> Message {
        var p = Patch()
        p.secret = password
        return .of(.number(session), .bytes(UUID().data), .bytes(c.id), .bytes(c.revision), p.value)
    }
}

struct Page: Equatable, Sendable {
    let origin: String
    /// If not, only the host is. That it is `https` at the usual port is a guess.
    let addressKnown: Bool
    /// If so, this is only where the item was saved for.
    var suggested = false
    /// The site of the page that holds this one in a frame, if it is another.
    var outer: String?
}

/// An item that fits the page, without anything secret.
struct Candidate: Equatable, Sendable {
    let id: Data
    let revision: Data
    let title: String
    let username: String
    /// The saved address that fits. May be another one of the same site.
    let saved: String

    static func read(_ reply: Data) throws -> [Candidate] {
        guard case .list(let all) = try reply.withUnsafeBytes({ try Value(reading: $0) }) else { throw BadMessage() }
        return try all.map {
            var p = try Parts($0, 5)
            return Candidate(id: try p.bytes(), revision: try p.bytes(), title: try p.text(), username: try p.text(), saved: try p.text())
        }
    }
}
