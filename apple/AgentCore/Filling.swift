import Foundation
import GluonCore

/// What a program that fills in pages asks for. Only the vault reads the page.
struct Filling: Sendable {
    let wanted: Wanted
    let item: Data?
    /// macOS found the page for a name it had from us, and does not tell which one it is.
    let suggested: Bool
    private let page: [Value]

    init(_ m: Message, _ op: FillOp, from program: Program) throws {
        try m.expect(op == .fill ? 4 : 3)
        guard let wanted = Wanted(rawValue: try m.number(0)) else { throw BadMessage() }
        self.wanted = wanted
        suggested = try m.number(1) == 3
        page = [.number(suggested ? 1 : try m.number(1)), try m.value(2)]
        let named = op == .fill ? try m.list(3) : nil
        item = try named.flatMap { $0.count == 0 ? nil : try $0.data(0) }
        if let named, named.count > 1 { throw BadMessage() }
        guard !suggested || item != nil else { throw BadMessage() }
        // Chrome always knows the address. And it has never seen an item that it could name.
        if program == .chromeHost, try m.number(1) != 1 || item != nil { throw BadMessage() }
    }

    /// The page as the owner is shown it, read by the same code that compares it with the items.
    func origin() throws -> Page {
        let r = try Message(try RustVault().call(0, .pageOrigin, try Message(list: page)))
        let origin = try r.list(0)
        guard origin.count == 1, case .text(let o) = try origin.value(0) else { throw Failure.badPage }
        return Page(origin: o, addressKnown: try r.number(1) == 1 && !suggested, suggested: suggested)
    }

    func request(_ session: UInt64) throws -> Message { try Message(list: [.number(session), .number(wanted.rawValue)] + page) }
    func request(_ session: UInt64, _ c: Candidate, at time: UInt64) throws -> Message {
        try Message(list: [.number(session), .number(wanted.rawValue)] + page + [.bytes(c.id), .bytes(c.revision), .number(time)])
    }
}

struct Page: Equatable, Sendable {
    let origin: String
    /// If not, only the host is. That it is `https` at the usual port is a guess.
    let addressKnown: Bool
    /// If so, this is only where the item was saved for.
    var suggested = false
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
