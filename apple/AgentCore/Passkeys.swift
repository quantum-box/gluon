import Foundation
import GluonCore

// A site is named by the extension. Only the browser knows which page asks and that it belongs to that
// site, so what the owner says yes to is the site.
//
// Every signature and every new passkey states that the owner was verified. So each needs a yes of its own
// that names the site and the account. The yes that opens the vault cannot name the account.

struct PasskeyLogin: Sendable {
    let site: String
    private let allowed: Value
    private let hash: Data
    let chosen: (item: Data, credential: Data)?

    init(_ m: Message, _ op: FillOp) throws {
        let signing = op == .signIn
        try m.expect(signing ? 4 : 2)
        (site, allowed) = (try m.text(0), try m.value(signing ? 2 : 1))
        hash = signing ? try m.data(1) : Data()
        // The vault refuses it too, but only after the owner was asked.
        guard !signing || hash.count == 32 else { throw BadMessage() }
        guard signing, try m.list(3).count > 0 else {
            chosen = nil
            return
        }
        try m.list(3).expect(1)
        let one = try m.list(3).list(0)
        try one.expect(2)
        chosen = (try one.data(0), try one.data(1))
    }

    /// Whether it could be done at all. Needs no open vault, so nobody is asked in vain.
    func check() throws { try PasskeyFound.check([.text(site), .list([])]) }

    func match(_ session: UInt64) throws -> Message { try Message(list: [.number(session), .text(site), allowed]) }
    func sign(_ session: UInt64, _ k: PasskeyFound) throws -> Message {
        try Message(list: [.number(session), .text(site), .bytes(hash), allowed, .bytes(k.id), .bytes(k.revision), .bytes(k.credential)])
    }
}

struct PasskeyRegistration: Sendable {
    let site: String
    let userName: String
    private let parts: [Value]

    init(_ m: Message) throws {
        try m.expect(5)
        (site, userName) = (try m.text(0), try m.text(1))
        parts = try (0..<5).map(m.value)
    }

    func check() throws { try PasskeyFound.check([parts[0], .list([.list(Array(parts[1...]))])]) }

    func plan(_ session: UInt64, _ now: UInt64) throws -> Message { try Message(list: [.number(session), .number(now)] + parts) }
    /// Names what the owner was told, so that nothing else can come of it.
    func create(_ session: UInt64, _ now: UInt64, _ plan: PasskeyPlan) throws -> Message {
        var told = [Value]()
        if case .again(let c) = plan { told = [.list([.bytes(c.id), .bytes(c.revision)])] }
        return try Message(list: [.number(session), .number(now)] + parts + [.list(told)])
    }
}

/// What a new passkey would become.
enum PasskeyPlan: Equatable, Sendable {
    /// An item of its own. Nothing that is there is touched.
    case new
    /// Made a moment ago and never used, so the site may not have got it. It gets the same passkey again.
    case again(Named)
    /// The site wants no other beside this one.
    case excluded(Named)

    struct Named: Equatable, Sendable {
        let id: Data
        let revision: Data
        let title: String
        let username: String
    }
    var item: Named? {
        switch self {
        case .new: nil
        case .again(let c), .excluded(let c): c
        }
    }

    static func read(_ reply: Data) throws -> PasskeyPlan {
        var p = try Parts(try reply.withUnsafeBytes { try Value(reading: $0) }, 2)
        let n = try p.number()
        let items = try p.each(parts: 4) { Named(id: try $0.bytes(), revision: try $0.bytes(), title: try $0.text(), username: try $0.text()) }
        switch (n, items.first) {
        case (0, nil): return .new
        case (1, let c?): return .again(c)
        case (2, let c?): return .excluded(c)
        default: throw BadMessage()
        }
    }
}

/// A passkey of the site that is asked about, without its key.
struct PasskeyFound: Equatable, Sendable {
    let id: Data
    let revision: Data
    let title: String
    /// What the site called the account.
    let user: String
    let credential: Data
    /// By which the site knows the account.
    let userHandle: Data

    static func read(_ reply: Data) throws -> [PasskeyFound] {
        guard case .list(let all) = try reply.withUnsafeBytes({ try Value(reading: $0) }) else { throw BadMessage() }
        return try all.map {
            var p = try Parts($0, 6)
            return PasskeyFound(
                id: try p.bytes(), revision: try p.bytes(), title: try p.text(), user: try p.text(), credential: try p.bytes(), userHandle: try p.bytes())
        }
    }

    fileprivate static func check(_ parts: [Value]) throws {
        do { _ = try RustVault().call(0, .passkeyCheck, try Message(list: parts)) } catch Failure.badSite {
            throw Failure.badPage
        } catch let f as Failure where [.unsupportedFormat, .resourceLimit].contains(f) {
            throw Failure.passkeyNotPossible
        }
    }
}
