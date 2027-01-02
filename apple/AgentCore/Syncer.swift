import Foundation
import GluonCore
import GluonPhoneLink

/// One request to the sync server, as the vault made it.
package struct SyncQuestion: Sendable {
    package let group: String, at: UInt64, more: String, pass: String
    package let send: (access: String?, body: Data)?

    init(_ reply: Data) throws {
        var p = try Parts(try reply.withUnsafeBytes { try Value(reading: $0) }, 5)
        (group, at, more, pass) = (try p.text(), try p.number(), try p.text(), try p.text())
        send = try p.each(parts: 2) { (access: try $0.texts().first, body: try $0.bytes()) }.first
    }
}

/// One request for what a new device finds with the Secret Key, or for the group while it comes in.
package struct KeyQuestion: Sendable {
    package let method: String, path: String, pass: String
    package let header: (name: String, value: String)?, body: Data

    init(_ p: inout Parts) throws {
        (method, path, pass) = (try p.text(), try p.text(), try p.text())
        header = try p.each(parts: 2) { (name: try $0.text(), value: try $0.text()) }.first
        body = try p.bytes()
    }
}

package protocol SyncServing: Sendable {
    func ask(_ q: SyncQuestion) async throws -> (status: Int, body: Data)
    func ask(_ q: KeyQuestion) async throws -> (status: Int, body: Data)
}

/// Keeps the open vault and the sync server together. Decides only when: what is sent, and what becomes of an
/// answer, is up to the vault. Everything ends with a lock.
@MainActor package final class Syncer {
    /// To the open vault, in the session that this began in.
    typealias Ask = @MainActor (Op, [Value]) async throws -> Data

    static let every = Duration.seconds(30)
    /// While another device is about to let this one in.
    static let soon = Duration.seconds(5)
    static let longest = Duration.seconds(10 * 60)
    static let meetingLimit = Duration.seconds(5 * 60)
    /// A server could say for ever that there is more.
    private static let requestsMax = 2000

    private let server: any SyncServing
    private let box: any Mailbox
    private let pause: Duration
    private let time: @Sendable () -> Date
    /// Something is different on the screen, or in the vault.
    var changed: @MainActor () -> Void = {}

    private var session: UInt64?
    private var running: Task<Void, Never>?
    /// Counts sessions and ends. What belongs to an earlier one means nothing any more.
    private var turn = 0
    private var due: ContinuousClock.Instant?
    /// Something was changed while an exchange was running.
    private var hurried = false
    /// The change in the vault up to which everything was compared.
    private var seen: UInt64?
    private var failures = 0
    private var trouble: Failure?
    private var conflicts: [Data] = []
    private var left = 0
    /// Items of other people that were changed here in vain, and what is wrong only with what is shared.
    private var kept: [Data] = []
    private var sharing: Failure?
    /// Whom the owner knows and what is shared, as the vault said it.
    private var people: [Data]?
    /// The owner decided something about sharing. That is no change in the vault, but has to be acted on.
    private var decided = true
    private var last: Date?
    /// How much of its room on the server is used, in percent.
    private var used = 0
    /// What the exchange has last found, to tell the windows when it is no longer so.
    private var found: Look?
    private var meeting: Meeting?
    /// The window that waits until this device has come in with the Secret Key.
    private var entering: (id: UUID, client: UUID)?
    private var key = SyncState.Key.none

    /// Two devices that look for each other, for the window that asked.
    private struct Meeting: Equatable {
        let id = UUID()
        let client: UUID
        /// Another device of the owner, or someone else. What is said of one must never count for the other.
        let kind: SyncCode.Kind
        let request: Place, reply: Place
        var digits: String?
    }

    /// `box` carries the two letters that make a device known, the same way as those for the phone.
    package init(_ server: any SyncServing, _ box: any Mailbox, every pause: Duration = .seconds(1), time: @escaping @Sendable () -> Date = { Date() }) {
        (self.server, self.box, self.pause, self.time) = (server, box, pause, time)
    }

    /// At a lock.
    func stop() {
        turn += 1
        running?.cancel()
        part()
        (running, session, seen, due, failures, trouble, conflicts, left, last, found) = (nil, nil, nil, nil, 0, nil, [], 0, nil, nil)
        (kept, sharing, people, decided, key, used) = ([], nil, nil, true, .none, 0)
    }

    // MARK: Exchanging

    /// Often, while the vault is open.
    func tend(_ session: UInt64, now: ContinuousClock.Instant, _ ask: @escaping Ask) {
        begin(session)
        guard running == nil, entering == nil, due.map({ now >= $0 }) ?? true else { return }
        start(now, ask)
    }
    /// Something was changed that others should have.
    func hurry() { (due, failures, hurried, decided) = (nil, 0, true, true) }

    /// Returns when everything has been exchanged once, or could not be.
    func flush(_ session: UInt64, now: ContinuousClock.Instant, _ ask: @escaping Ask) async {
        begin(session)
        let mine = turn
        while let running, mine == turn { await running.value }
        guard mine == turn else { return }
        start(now, ask)
        await running?.value
    }

    /// Before anything that belongs to this session, a meeting too: whatever is from an earlier one ends here.
    func begin(_ new: UInt64) {
        guard session != new else { return }
        stop()
        session = new
    }

    private func start(_ now: ContinuousClock.Instant, _ ask: @escaping Ask) {
        let mine = turn
        hurried = false
        running = Task {
            var wait = Self.every
            do {
                wait = try await exchange(ask, mine)
                guard mine == turn else { return }
                failures = 0
                tell(nil)
            } catch {
                guard mine == turn else { return }
                failures += 1
                wait = min(Self.every * (1 << min(failures - 1, 5)), Self.longest)
                tell(error as? Failure ?? .syncUnreachable)
            }
            (running, due) = (nil, hurried ? nil : now + wait)
        }
    }

    private func tell(_ new: Failure?) {
        guard new != trouble else { return }
        trouble = new
        changed()
    }

    /// Returns when to look again.
    private func exchange(_ ask: Ask, _ mine: Int) async throws -> Duration {
        func still() throws { if mine != turn || Task.isCancelled { throw CancellationError() } }
        /// Another device may have come or gone without any item having changed.
        func see() async throws -> Look {
            let new = try await look(ask)
            try still()
            defer { found = new }
            if let found, found != new { changed() }
            return new
        }
        guard [.on, .waiting].contains(try await see().situation) else { return Self.every }
        var arrived = false
        for _ in 0..<Self.requestsMax {
            let q = try SyncQuestion(try await ask(.syncRequest, []))
            let answer: (status: Int, body: Data)
            do { answer = try await server.ask(q) } catch { throw Failure.syncUnreachable }
            try still()
            let outcome = try Message(try await ask(.syncAnswered, [.number(UInt64(clamping: answer.status)), .bytes(answer.body)])).number(0)
            try still()
            switch outcome {
            case 0:
                arrived = true
                continue
            case 1: break
            case 2: throw Failure.syncUnreachable
            case 3: throw Failure.syncUnknown
            // Until the other device has let this one in, that is all the server can say.
            case 4: if try await look(ask).situation == .waiting { return Self.soon } else { throw Failure.syncShut }
            case 5: throw Failure.syncFull
            case 6: continue // the next of several groups
            default: throw BadMessage()
            }
            let now = try await see()
            guard now.situation == .on else { return Self.soon }
            if now.conflicting { throw Failure.syncConflicting }
            let change = try Message(try await ask(.state, [])).number(1)
            try still()
            if arrived || decided || change != seen {
                decided = false
                var p = try Parts(try await ask(.syncStep, []).withUnsafeBytes { try Value(reading: $0) }, 8)
                try still()
                let (brought, conflicts) = (try p.number(), try p.ids())
                let left = try p.ids().count + p.ids().count
                let (kept, sharing) = (try p.ids(), Failure(number: try p.number()))
                let (more, used) = (try p.flag(), Int(clamping: try p.number()))
                (seen, arrived) = (change, false) // what it brought is one more change, and is looked at once more
                let different = conflicts != self.conflicts || left != self.left || kept != self.kept || sharing != self.sharing || used != self.used
                (self.conflicts, self.left, self.kept, self.sharing, self.used) = (conflicts, left, kept, sharing, used)
                // Someone may have come in without any item having changed.
                // What becomes of a whole vault is said only in the second answer.
                var people: [Data]?
                if let all = try? await ask(.shareState, []), let vaults = try? await ask(.shareVaults, []) { people = [all, vaults] }
                try still()
                defer { self.people = people }
                if brought > 0 || different || people != self.people { changed() }
                if more { continue }
            }
            last = time()
            if try await tendKey(ask, still) { continue }
            return Self.every
        }
        throw Failure.syncUnreachable
    }

    /// Puts what the Secret Key opens on the server, and takes away what is over. Returns whether the devices are
    /// to be told something first. That it did not work is no trouble for the items: it is tried again.
    private func tendKey(_ ask: Ask, _ still: () throws -> Void) async throws -> Bool {
        var more = false
        for _ in 0..<8 {
            let (q, sending) = try await keyQuestion(ask)
            try still()
            more = sending
            guard let q, let answer = try? await server.ask(q) else { break }
            try still()
            do { guard try await outcome(answer, ask) < 2 else { break } } catch Failure.syncRefused { break }
        }
        let new = try await keyState(ask)
        try still()
        if new != key {
            key = new
            changed()
        }
        return more
    }
    private func keyQuestion(_ ask: Ask) async throws -> (KeyQuestion?, sending: Bool) {
        var p = try Parts(try await ask(.spareRequest, []).withUnsafeBytes { try Value(reading: $0) }, 2)
        return (try p.each(parts: 5) { try KeyQuestion(&$0) }.first, try p.flag())
    }
    private func outcome(_ answer: (status: Int, body: Data), _ ask: Ask) async throws -> UInt64 {
        try Message(try await ask(.spareAnswered, [.number(UInt64(clamping: answer.status)), .bytes(answer.body)])).number(0)
    }
    private func keyState(_ ask: Ask) async throws -> SyncState.Key {
        guard let k = SyncState.Key(rawValue: try Message(try await ask(.spareState, [])).number(0)) else { throw BadMessage() }
        return k
    }

    private struct Look: Equatable {
        let situation: SyncState.Situation
        let devices: [SyncState.Device]
        let conflicting: Bool
    }
    private func look(_ ask: Ask) async throws -> Look {
        var p = try Parts(try await ask(.syncState, []).withUnsafeBytes { try Value(reading: $0) }, 3)
        guard let s = SyncState.Situation(rawValue: try p.number()) else { throw BadMessage() }
        let devices = try p.each(parts: 4) { SyncState.Device(id: try $0.bytes(), manages: try $0.number() == 3, isThis: try $0.flag(), byKey: try $0.flag()) }
        return Look(situation: s, devices: devices, conflicting: try p.flag())
    }
    func state(_ ask: Ask) async throws -> SyncState {
        let now = try await look(ask)
        let key = now.situation == .on ? try await keyState(ask) : .none
        return SyncState(
            possible: true, situation: now.situation, devices: now.devices, trouble: now.conflicting ? .syncConflicting : now.situation == .off ? nil : trouble,
            conflicts: conflicts, left: left, last: last, kept: kept, sharing: sharing, key: key, used: used)
    }

    // MARK: Adding a device, or getting to know someone

    /// What the new device, or the other person, has to read from this screen.
    func invite(_ kind: SyncCode.Kind, _ client: UUID, _ ask: Ask) async throws -> String {
        part()
        let mine = turn
        let r = try Message(try await ask(kind == .device ? .syncInvite : .shareGreet, []))
        let new = Meeting(client: client, kind: kind, request: Place(name: try r.text(1)), reply: Place(name: try r.text(2)))
        // Also finds out now whether the server can be reached.
        do { _ = try await box.take(at: new.request) } catch { throw Failure.phoneUnreachable }
        guard mine == turn else { throw Failure.sessionExpired }
        meeting = new
        return SyncCode.text(try r.data(0), kind)
    }
    /// Waits until a device has read it. Returns the digits to compare. It is not let in yet.
    func applicant(_ kind: SyncCode.Kind, _ client: UUID, _ ask: Ask) async throws -> String {
        guard let m = meeting, m.client == client, m.kind == kind, m.digits == nil else { throw Failure.notFound }
        let r = try Message(try await ask(kind == .device ? .syncApplicant : .shareGreeted, [.bytes(try await letter(at: m.request, m))]))
        do { try await box.put(try r.data(1), at: m.reply) } catch { throw Failure.phoneUnreachable }
        return try met(m, try r.text(0))
    }

    /// On the new device, or for the other person. Returns the digits to compare.
    func join(_ kind: SyncCode.Kind, _ code: String, _ client: UUID, _ ask: Ask) async throws -> String {
        part()
        let mine = turn
        guard let code = SyncCode.read(code, kind) else { throw Failure.badSyncCode }
        let r: Message
        do { r = try Message(try await ask(kind == .device ? .syncJoin : .shareAnswer, [.bytes(code)])) } catch Failure.syncRefused { throw Failure.badSyncCode }
        guard mine == turn else { throw Failure.sessionExpired }
        let m = Meeting(client: client, kind: kind, request: Place(name: try r.text(1)), reply: Place(name: try r.text(2)))
        meeting = m
        do { try await box.put(try r.data(0), at: m.request) } catch { throw Failure.phoneUnreachable }
        let reply = try await letter(at: m.reply, m)
        tidy([m.request, m.reply])
        return try met(m, try Message(try await ask(kind == .device ? .syncJoined : .shareAnswered, [.bytes(reply)])).text(0))
    }

    /// Without any other device. Returns once this one is in the list. If that ends halfway, the same device comes in
    /// at the next try.
    func enter(_ code: String, password: String, manages: Bool, _ client: UUID, _ ask: Ask) async throws {
        part()
        let mine = turn, id = UUID()
        entering = (id, client)
        defer { if entering?.id == id { entering = nil } }
        func still() throws { if mine != turn { throw Failure.sessionExpired } else if entering?.id != id { throw Failure.notConfirmed } }
        do { _ = try await ask(.spareEnter, [.text(code), .text(password), .number(manages ? 3 : 2)]) } catch Failure.codeMistyped { throw Failure.badSecretKey }
        for _ in 0..<Self.requestsMax {
            try still()
            guard let q = try await keyQuestion(ask).0 else { throw BadMessage() }
            try still()
            let answer: (status: Int, body: Data)
            do { answer = try await server.ask(q) } catch { throw Failure.syncUnreachable }
            try still()
            switch try await outcome(answer, ask) {
            case 0: continue
            case 1: return
            case 2: throw answer.status == 429 ? Failure.tooManyTries : .syncUnreachable
            case 3: throw Failure.badSecretKey
            case 4: throw Failure.oldSecretKey
            case 5: throw Failure.syncFull
            default: throw BadMessage()
            }
        }
        throw Failure.syncUnreachable
    }

    /// The digits that this window's owner is comparing.
    func digits(_ kind: SyncCode.Kind, _ client: UUID) throws -> String {
        guard let m = meeting, m.client == client, m.kind == kind, let d = m.digits else { throw Failure.notFound }
        return d
    }

    /// Nobody waits any longer. With a client, only if it was that one's.
    func part(_ client: UUID? = nil) {
        if client == nil || entering?.client == client { entering = nil }
        guard let m = meeting, client == nil || m.client == client else { return }
        meeting = nil
        // The answer stays until the other one has taken it, or for the server's few minutes.
        tidy(m.digits == nil ? [m.request, m.reply] : [m.request])
    }

    private func met(_ m: Meeting, _ digits: String) throws -> String {
        guard meeting?.id == m.id else { throw Failure.notConfirmed }
        meeting?.digits = digits
        return digits
    }
    private func letter(at place: Place, _ m: Meeting) async throws -> Data {
        let end = ContinuousClock.now + Self.meetingLimit
        while meeting?.id == m.id, ContinuousClock.now < end {
            if let letter = try? await box.take(at: place) { return letter }
            try await Task.sleep(for: pause)
        }
        throw Failure.notConfirmed
    }
    private func tidy(_ places: [Place]) {
        Task { [box] in for p in places { try? await box.remove(at: p) } }
    }
}
