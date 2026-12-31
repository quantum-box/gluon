import CryptoKit
import Foundation
import GluonCore
import GluonPhoneLink
import Security

/// The phone that may say yes, as the agent keeps it.
package struct PhoneRecord: Codable, Equatable, Sendable {
    let pair: Pair
    let key: Data
    package let name: String
}

@MainActor package protocol PhoneKeeping {
    func load() -> PhoneRecord?
    func save(_ r: PhoneRecord) throws
    func remove() throws
}

/// Where no other program can put a phone of its own.
@MainActor package struct PhoneKeychain: PhoneKeeping {
    private let group: String
    package init(group: String) { self.group = group }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "gluon-phone", kSecAttrAccount: "phone", kSecAttrAccessGroup: group,
         kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false]
    }
    package func load() -> PhoneRecord? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let d = found as? Data else { return nil }
        return try? JSONDecoder().decode(PhoneRecord.self, from: d)
    }
    package func save(_ r: PhoneRecord) throws {
        try remove()
        // Readable while the screen is locked, but only on this Mac.
        let new: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(r), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        guard SecItemAdd(item.merging(new) { $1 } as CFDictionary, nil) == errSecSuccess else { throw Failure.storage }
    }
    package func remove() throws {
        guard [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(item as CFDictionary)) else { throw Failure.storage }
    }
}

/// Remembers that the owner does not want to be asked each time.
@MainActor package protocol TrustKeeping {
    func load() -> Bool
    func save(_ trusted: Bool) throws
}

/// Where no other program can say so for the owner.
@MainActor package struct TrustKeychain: TrustKeeping {
    private let group: String
    package init(group: String) { self.group = group }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "gluon-trust", kSecAttrAccount: "window", kSecAttrAccessGroup: group,
         kSecUseDataProtectionKeychain: true, kSecAttrSynchronizable: false]
    }
    package func load() -> Bool { SecItemCopyMatching(item as CFDictionary, nil) == errSecSuccess }
    package func save(_ trusted: Bool) throws {
        guard [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(item as CFDictionary)) else { throw Failure.storage }
        guard trusted else { return }
        let new: [CFString: Any] = [kSecValueData: Data([1]), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        guard SecItemAdd(item.merging(new) { $1 } as CFDictionary, nil) == errSecSuccess else { throw Failure.storage }
    }
}

/// The secret that opens the vault, sealed for the key inside the phone. The Mac alone cannot open it. Only
/// in memory, as the one for Touch ID.
struct PhoneHalf {
    let id = UUID()
    let partner: Data
    private let box: AES.GCM.SealedBox
    private let since: ContinuousClock.Instant

    init(_ secret: Data, _ phone: PhoneRecord, now: ContinuousClock.Instant) throws {
        let once = P256.KeyAgreement.PrivateKey()
        box = try AES.GCM.seal(secret, using: Self.key(try once.sharedSecretFromKeyAgreement(with: .init(x963Representation: phone.key)).raw))
        (partner, since) = (once.publicKey.x963Representation, now)
    }
    func isGood(now: ContinuousClock.Instant) -> Bool { now - since < Enrolment.life }
    func open(_ shared: Data) throws -> Data { try AES.GCM.open(box, using: Self.key(shared)) }

    private static func key(_ shared: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), info: Data("gluon phone unlock".utf8), outputByteCount: 32)
    }
}

/// The Mac's side of the way to the phone.
@MainActor package final class PhoneLine {
    static let pairingLimit = Duration.seconds(5 * 60)

    private let relay: URL
    private let box: any Mailbox
    private let store: any PhoneKeeping
    private let every: Duration
    private(set) var phone: PhoneRecord?
    private var pairing: Pair?
    /// Who answered it. The owner may say no by mistake, and the phone says it only once.
    private var greeted: PhoneRecord?
    /// Removing the last letters. The next ones go to the same places.
    private var tidying: Task<Void, Never>?

    package init(_ relay: URL, _ box: any Mailbox, _ store: any PhoneKeeping, every: Duration = .seconds(1)) {
        (self.relay, self.box, self.store, self.every) = (relay, box, store, every)
        phone = store.load().flatMap { $0.pair.relay == relay ? $0 : nil } // it would wait at another server
    }

    // MARK: Pairing

    /// What the phone has to read from the screen.
    func start() async throws -> String {
        guard phone == nil else { throw Failure.alreadyExists }
        let new = Pair(relay: relay)
        do { _ = try await box.take(at: new.place(.hello)) } catch { throw Failure.phoneUnreachable }
        pairing = new
        return new.code
    }
    /// Whether a phone has read it already.
    func isGreeted() async -> Bool {
        guard let pair = pairing, let letter = try? await box.take(at: pair.place(.hello)) else { return false }
        return (try? pair.open(letter, as: .hello)) != nil
    }
    /// Waits until a phone has read it. Counts for nothing until it is kept.
    func greeting() async throws -> PhoneRecord {
        guard let pair = pairing else { throw Failure.notFound }
        if let greeted, greeted.pair == pair { return greeted }
        defer { tidy([pair.place(.hello)]) }
        let end = ContinuousClock.now + Self.pairingLimit
        while pairing == pair, ContinuousClock.now < end {
            if let letter = try? await box.take(at: pair.place(.hello)), let bytes = try? pair.open(letter, as: .hello),
               let h = try? JSONDecoder().decode(Hello.self, from: bytes), (try? P256.KeyAgreement.PublicKey(x963Representation: h.key)) != nil {
                let new = PhoneRecord(pair: pair, key: h.key, name: PromptText.clean(h.name))
                greeted = new
                return new
            }
            try await Task.sleep(for: every)
        }
        throw Failure.notConfirmed
    }
    func isPairing(_ r: PhoneRecord) -> Bool { pairing == r.pair }
    func keep(_ r: PhoneRecord) throws {
        try store.save(r)
        (phone, pairing, greeted) = (r, nil, nil)
        // If it gets lost, the first question tells the phone as well.
        Task { [box] in if let letter = try? r.pair.seal(Data(), as: .welcome) { try? await box.put(letter, at: r.pair.place(.welcome)) } }
    }
    func stopPairing() { (pairing, greeted) = (nil, nil) }
    func remove() throws {
        stopPairing()
        try store.remove()
        if let phone { tidy([phone.pair.place(.welcome)]) }
        phone = nil
    }

    // MARK: Asking

    /// Returns what the phone sent along with its yes: nothing, or what opens the half.
    func ask(_ text: String, until: Date, half: Data? = nil) async throws -> Data {
        guard let phone else { throw PromptEnd.failed }
        await tidying?.value
        try Task.checkCancellation()
        let lock = P256.KeyAgreement.PrivateKey()
        let id = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let q = Question(id: id, text: text, until: until, lock: lock.publicKey.x963Representation, half: half)
        // The phone covers the letter as it opens it, so with what fills it up.
        let letter = try phone.pair.seal(try JSONEncoder().encode(q), as: .question)
        let bytes = try phone.pair.open(letter, as: .question)
        defer { tidy([phone.pair.place(.question), phone.pair.place(.answer)]) }
        try await box.put(letter, at: phone.pair.place(.question))
        while true {
            try await Task.sleep(for: every)
            guard self.phone == phone else { throw PromptEnd.withdrawn } // taken away meanwhile
            // One that cannot be fetched now may come later, and an old one is none.
            guard let letter = try? await box.take(at: phone.pair.place(.answer)), let d = try? phone.pair.open(letter, as: .answer),
                  let a = try? JSONDecoder().decode(Answer.self, from: d), a.id == id else { continue }
            guard let yes = a.yes else { throw PromptEnd.cancelled }
            let shared = try lock.sharedSecretFromKeyAgreement(with: .init(x963Representation: phone.key))
            return try Yes.check(yes, shared, question: bytes)
        }
    }

    private func tidy(_ places: [Place]) {
        let (before, box) = (tidying, box)
        tidying = Task {
            await before?.value
            for p in places { try? await box.remove(at: p) }
        }
    }
}

/// The same question on the Mac and on the phone. The first yes or no counts for both.
@MainActor final class PhonePrompt: Prompt {
    private let line: PhoneLine
    private let mac: (any Prompt)?
    private let until: Date
    private var asking: Task<Data, any Error>?
    private var over = false

    init(_ line: PhoneLine, beside mac: (any Prompt)?, until: Date) { (self.line, self.mac, self.until) = (line, mac, until) }

    func confirm(_ text: String) async throws {
        guard !over, let mac else { throw PromptEnd.withdrawn }
        let (ends, tell) = AsyncStream<Result<Void, any Error>>.makeStream()
        let phone = Task { [line, until] in try await line.ask(text, until: until) }
        asking = phone
        Task { do { try await mac.confirm(text); tell.yield(.success(())) } catch { tell.yield(.failure(error)) } }
        Task { tell.yield(await phone.result.map { _ in }) }
        defer { cancel() }
        var left = 2
        for await end in ends {
            left -= 1
            switch end {
            case .success: return
            case .failure(PromptEnd.cancelled): throw PromptEnd.cancelled
            // Without the server the Mac still asks, and without a free sensor the phone does.
            case .failure(let e): if left == 0 { throw e }
            }
        }
        throw PromptEnd.withdrawn
    }

    /// Only on the phone: the Mac is locked.
    func open(_ half: PhoneHalf, _ text: String) async throws -> Data {
        guard !over else { throw PromptEnd.withdrawn }
        let phone = Task { [line, until] in try await line.ask(text, until: until, half: half.partner) }
        asking = phone
        return try half.open(try await phone.value)
    }

    func agree(_ key: Data, with partner: P256.KeyAgreement.PublicKey, _ text: String) async throws -> SharedSecret { throw PromptEnd.failed }
    func choose(_ text: String, from names: [String]) async throws -> Int { throw PromptEnd.failed }

    func cancel() {
        over = true
        asking?.cancel()
        mac?.cancel()
    }
}
