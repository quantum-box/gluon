import Foundation

/// What macOS may show under a login field: a site and a user name. Never the item's title, and no secret.
package struct Suggestion: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case password, code
        /// By both, macOS finds the one that a site asks for. Every site gets them at each login.
        case passkey(credential: Data, userHandle: Data)
    }
    package let kind: Kind
    /// An address, as the vault compares it with pages. The rp id for a passkey.
    package let site: String
    package let user: String
    package let item: Data

    package init(_ kind: Kind, site: String, user: String, item: Data) { (self.kind, self.site, self.user, self.item) = (kind, site, user, item) }

    package var value: Value {
        let (number, key): (UInt64, Value?) = switch kind {
        case .password: (1, nil)
        case .code: (2, nil)
        case .passkey(let c, let u): (3, .list([.bytes(c), .bytes(u)]))
        }
        return .list([.number(number), .text(site), .text(user), .bytes(item), .maybe(key)])
    }
    package init(_ p: inout Parts) throws {
        let number = try p.number()
        (site, user, item) = (try p.text(), try p.text(), try p.bytes())
        let keys = try p.each(parts: 2) { Kind.passkey(credential: try $0.bytes(), userHandle: try $0.bytes()) }
        switch (number, keys.first) {
        case (1, nil): kind = .password
        case (2, nil): kind = .code
        case (3, let k?): kind = k
        default: throw BadMessage()
        }
    }
}

/// How macOS keeps the item of a suggestion, and gives it back when it is chosen.
package struct Record: Equatable, Sendable {
    package let item: Data
    package init(_ item: Data) { self.item = item }
    package var text: String { item.map { String(format: "%02x", $0) }.joined() }
    package init?(text: String) {
        let digits = Array(text.utf8)
        guard digits.count == 32 else { return nil }
        let bytes = stride(from: 0, to: 32, by: 2).compactMap { at in UInt8(String(decoding: digits[at..<at + 2], as: UTF8.self), radix: 16) }
        guard bytes.count == 16 else { return nil }
        item = Data(bytes)
        guard self.text == text else { return nil } // a sign counts as a digit there
    }
}
