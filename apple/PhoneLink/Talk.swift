import CryptoKit
import Foundation

/// Carries sealed letters between the Mac and the phone. It is not trusted: it can lose, delay and repeat
/// them, and sees nothing but their size and time.
package protocol Mailbox: Sendable {
    /// Replaces what was there.
    func put(_ letter: Data, at place: Place) async throws
    func take(at place: Place) async throws -> Data?
    func remove(at place: Place) async throws
}

package struct Place: Hashable, Sendable {
    package let name: String
    package init(name: String) { self.name = name }
}

/// `welcome` is empty: the Mac's owner has said yes to this phone.
package enum Letter: String, Sendable { case hello, question, answer, welcome }

/// What the Mac shows as a picture and the phone reads with its camera. Whoever has it can read and write
/// letters, but cannot say yes: that takes the key inside the phone.
package struct Pair: Codable, Equatable, Sendable {
    private static let start = "gluon-phone:1:"
    private let secret: Data
    package let relay: URL

    package init(relay: URL) { (secret, self.relay) = (SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, relay) }
    package init?(code: String) {
        let parts = code.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard code.hasPrefix(Self.start), parts.count == 4, let d = Data(base64Encoded: parts[2]), d.count == 32, let relay = Self.relay(parts[3]) else { return nil }
        (secret, self.relay) = (d, relay)
    }
    /// The one that stands after another code, in a picture that serves for both.
    package init?(beside code: String) {
        guard let mine = code.split(whereSeparator: \.isWhitespace).dropFirst().first(where: { $0.hasPrefix(Self.start) }) else { return nil }
        self.init(code: String(mine))
    }
    package var code: String { Self.start + secret.base64EncodedString() + ":" + relay.absoluteString }

    /// Only a server's address, and only with `https`.
    package static func relay(_ s: String) -> URL? {
        guard let u = URLComponents(string: s), u.scheme == "https", u.host?.isEmpty == false, u.user == nil, u.password == nil, ["", "/"].contains(u.path), u.query == nil, u.fragment == nil else { return nil }
        return u.url
    }

    package func place(_ l: Letter) -> Place {
        let name = key("place", l).withUnsafeBytes { $0.prefix(16).map { String(format: "%02x", $0) }.joined() }
        return Place(name: name)
    }

    /// A key of its own for each kind, so that no letter can pass for another kind.
    private func key(_ use: String, _ l: Letter) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), info: Data("gluon phone \(use) \(l.rawValue)".utf8), outputByteCount: 32)
    }

    /// All short ones have the same size, or it would tell something about the name of the item.
    package func seal(_ text: Data, as l: Letter) throws -> Data {
        let size = (text.count / 2048 + 1) * 2048
        return try ChaChaPoly.seal(text + Data(repeating: 0x20, count: size - text.count), using: key("letter", l)).combined // JSON may end in spaces
    }
    package func open(_ letter: Data, as l: Letter) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: letter), using: key("letter", l))
    }
}

package struct Hello: Codable, Sendable {
    package let key: Data
    package let name: String
}

package struct Question: Codable, Sendable {
    package let id: Data
    package let text: String
    /// Only for showing. The Mac keeps the time itself.
    /// In seconds since 1970, because Android reads it too.
    private let seconds: Double
    package var until: Date { Date(timeIntervalSince1970: seconds) }
    /// Made for this question alone, so an answer is good for no other one.
    package let lock: Data
    /// Set if the vault is locked: the phone's key and this one together open its half.
    package let half: Data?

    private enum CodingKeys: String, CodingKey { case id, text, seconds = "until", lock, half }

    package init(id: Data, text: String, until: Date, lock: Data, half: Data?) {
        (self.id, self.text, seconds, self.lock, self.half) = (id, text, until.timeIntervalSince1970, lock, half)
    }
}

package struct Answer: Codable, Sendable {
    package let id: Data
    /// Nil is a no.
    package let yes: Data?
}

/// A yes that only the key inside the phone can make, for exactly the question that was on its screen.
package enum Yes {
    private static func key(_ shared: SharedSecret, _ question: Data) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(SHA256.hash(data: question)), sharedInfo: Data("gluon phone yes".utf8), outputByteCount: 32)
    }
    package static func make(_ shared: SharedSecret, question: Data, carrying more: Data) throws -> Data {
        try ChaChaPoly.seal(more, using: key(shared, question)).combined
    }
    package static func check(_ yes: Data, _ shared: SharedSecret, question: Data) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: yes), using: key(shared, question))
    }
}

extension SharedSecret {
    package var raw: Data { withUnsafeBytes { Data($0) } }
}
