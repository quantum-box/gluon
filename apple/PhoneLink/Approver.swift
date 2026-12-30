import CryptoKit
import Foundation

/// The key inside the phone. Using it takes the owner's face or finger.
package protocol PhoneKey: Sendable {
    var publicKey: P256.KeyAgreement.PublicKey { get }
    /// Asks the owner once for all of them.
    func agree(with partners: [P256.KeyAgreement.PublicKey]) async throws -> [SharedSecret]
}

/// A question as it arrived. The answer covers every byte of it.
package struct Asked: Sendable, Equatable {
    package let question: Question
    fileprivate let bytes: Data
    package static func == (a: Asked, b: Asked) -> Bool { a.bytes == b.bytes }
}

/// The phone's side.
package struct Approver: Sendable {
    private let pair: Pair
    private let key: any PhoneKey
    private let box: any Mailbox

    package init(_ pair: Pair, _ key: any PhoneKey, _ box: any Mailbox) { (self.pair, self.key, self.box) = (pair, key, box) }

    package func hello(from name: String) async throws {
        try await send(Hello(key: key.publicKey.x963Representation, name: name), .hello)
    }

    /// Whether the Mac's owner has said yes to this phone. Says so once.
    package func welcomed() async throws -> Bool {
        guard let letter = try await box.take(at: pair.place(.welcome)), (try? pair.open(letter, as: .welcome)) != nil else { return false }
        try? await box.remove(at: pair.place(.welcome))
        return true
    }

    /// Nil if there is none, or none that could still be answered.
    package func question(now: Date = Date()) async throws -> Asked? {
        guard let letter = try await box.take(at: pair.place(.question)), let bytes = try? pair.open(letter, as: .question),
              let q = try? JSONDecoder().decode(Question.self, from: bytes), q.until > now else { return nil }
        return Asked(question: q, bytes: bytes)
    }

    package func allow(_ a: Asked) async throws {
        let q = a.question
        let partners = try ([q.lock] + [q.half].compactMap { $0 }).map { try P256.KeyAgreement.PublicKey(x963Representation: $0) }
        let shared = try await key.agree(with: partners)
        let more = shared.count > 1 ? shared[1].raw : Data()
        try await send(Answer(id: q.id, yes: try Yes.make(shared[0], question: a.bytes, carrying: more)), .answer)
    }

    package func refuse(_ a: Asked) async throws { try await send(Answer(id: a.question.id, yes: nil), .answer) }

    private func send(_ v: some Encodable, _ l: Letter) async throws {
        try await box.put(try pair.seal(try JSONEncoder().encode(v), as: l), at: pair.place(l))
    }
}
