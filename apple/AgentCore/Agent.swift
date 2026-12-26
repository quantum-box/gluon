import Foundation
import GluonCore

/// A connected window. Gets news, never a decision.
package protocol Listening: AnyObject, Sendable {
    var id: UUID { get }
    @MainActor func ended(_ session: UInt64)
}

/// Holds the only open vault, and decides on every request whether it may pass.
@MainActor package final class Agent {
    package static let idleLimit = Duration.seconds(10 * 60)
    package static let openLimit = Duration.seconds(8 * 60 * 60)
    private static let checkEvery = Duration.seconds(5)

    private struct Open {
        let session: UInt64
    }

    private let folder: URL
    private let group: String
    private let engine: any VaultEngine
    private let touch: any Touch
    private let around: any Surroundings
    private let clipboard: any Clipboard
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let time: @Sendable () -> Date
    private let build: String
    private let exchange: Exchange
    private let gate: Gate
    /// One request at a time, so nothing changes between a check and what it allowed. Only locking goes past it.
    private let queue = DispatchQueue(label: "vault", qos: .userInitiated)

    private var clients: [UUID: any Listening] = [:]
    private var handle: UInt64?
    private var situation = Situation.nothingYet
    private var open: Open?
    /// A rescue is one step from being done, so leaving the Mac now matters as much as when open.
    private var examined = false
    private var enrolment: Enrolment?
    /// Counts locks. Whatever began before one is over.
    private var locks = 0
    private var closing: Task<Void, Never>?
    private var lastPresence: ContinuousClock.Instant
    private var lastCheck: ContinuousClock.Instant
    /// How a change of keys ended, if a window may not have heard it. Kept until the vault opens, because
    /// the owner must know which password counts.
    private var news: (op: Op, result: Result<Bool, Failure>)?
    /// The import that was looked at last. A later one ends the approval of the one before it.
    private var importing = (number: 0, items: 0)

    /// `folder` and `group` are ours to choose. No request can name either.
    package init(
        folder: URL, group: String, build: String, engine: any VaultEngine, touch: any Touch, around: any Surroundings, clipboard: any Clipboard,
        promptLimit: Duration = .seconds(30), clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, time: @escaping @Sendable () -> Date = { Date() }
    ) {
        (self.folder, self.group, self.build, self.engine, self.touch) = (folder, group, build, engine, touch)
        (self.around, self.clipboard, self.clock, self.time) = (around, clipboard, clock, time)
        (lastPresence, lastCheck) = (clock(), clock())
        exchange = Exchange(in: folder)
        gate = Gate(touch, limit: promptLimit, clock: clock)
        around.onLeaving { [weak self] in self?.lock(waiting: true) }
    }

    package func joined(_ c: any Listening) { clients[c.id] = c }
    /// Quitting the app does not lock, but nobody is left to get an answer.
    package func left(_ id: UUID) {
        clients[id] = nil
        gate.withdraw(for: id)
    }

    // MARK: Locking

    /// `waiting` returns only when the keys are gone, for when the Mac is about to sleep.
    package func lock(waiting: Bool = false) {
        locks += 1
        gate.withdraw()
        let told = open?.session ?? (examined ? 0 : nil)
        (open, examined, importing.items) = (nil, false, 0)
        if let told { for c in clients.values { c.ended(told) } }
        clipboard.clearOurs()
        guard let handle else { return }
        let direct = Direct(engine: engine, handle: handle)
        if waiting { return _ = try? direct.call(.lock, .of()) }
        let before = closing
        closing = Task {
            await before?.value
            _ = try? await background { try direct.call(.lock, .of()) }
        }
    }

    /// Also catches a missed notification: after a sleep, the time since the last look is too long.
    package func check() {
        let now = clock()
        let slept = now - lastCheck > Self.checkEvery * 12
        lastCheck = now
        guard open != nil || examined else { return }
        let idle = around.idle.map { $0 >= Self.idleLimit } ?? true
        let tooLong = open != nil && now - lastPresence >= Self.openLimit
        if around.screenLocked ?? true || idle || tooLong || slept { lock() }
    }

    package func watch() async {
        while !Task.isCancelled {
            check()
            try? await Task.sleep(for: Self.checkEvery)
        }
    }

    // MARK: Requests

    package func answer(_ op: UInt32, _ request: Data, _ file: FileHandle?, from client: UUID) async -> (Int32, Data) {
        do {
            return (0, try await run(op, try Message(request), file, client))
        } catch {
            return ((error as? Failure ?? .badRequest).rawValue, Data())
        }
    }

    private func run(_ number: UInt32, _ m: Message, _ file: FileHandle?, _ client: UUID) async throws -> Data {
        if let op = AgentOp(rawValue: number) {
            guard file == nil else { throw Failure.badRequest }
            switch op {
            case .hello:
                try m.expect(0)
                return Self.reply(.text(build))
            case .look:
                try m.expect(1)
                return try await look(again: try m.number(0) == 1)
            case .copy:
                try m.expect(4)
                return try await copy(m, client)
            case .unlockByTouch:
                try m.expect(0)
                return try await unlockByTouch(client)
            }
        }
        // No default: a new operation must be judged before it can pass.
        guard let op = Op(rawValue: number) else { throw Failure.notAllowed }
        switch op {
        case .open, .close, .unlockEnrolling, .unlockDevice, .forgetDevice, .siteOrigin:
            throw Failure.notAllowed
        case .checkPassword, .suggestPassword:
            return try await vault(op, m)
        case .lock:
            try m.expect(0)
            lock()
            await closing?.value
            return Self.reply()
        case .unlock:
            return try await unlock(m, client)
        case .create:
            try m.expect(2)
            return try await replace(op, m, asking: try m.number(1) == 0 ? nil : PromptText.startOver, client) { try $0.call(op, m) }
        case .restore:
            try m.expect(5)
            return try await replace(op, m, asking: try m.number(4) == 0 ? nil : PromptText.restore, client) { [exchange] direct in
                try exchange.with(copyOf: file) { try direct.call(op, try m.with([0: $0])) }
            }
        case .rescue:
            return try await replace(op, m, asking: nil, client) { try $0.call(op, m) }
        case .listRescuable:
            return try await vault(op, m)
        case .verifyBackup:
            return try await vault { [exchange] direct in
                try exchange.with(copyOf: file) { try direct.call(op, try m.with([0: $0])) }
            }
        case .examine:
            let before = locks
            let found = try await vault(op, m)
            guard before == locks else { throw Failure.sessionExpired }
            examined = true
            return found
        case .state, .list, .add, .prepareRecovery, .prepareRotation:
            return try await opened(m) { try $0.call(op, m) }
        case .confirmRecovery, .rotate:
            return try await changeKeys(op, m, client)
        case .backup:
            try m.expect(4)
            return try await opened(m) { [exchange] direct in
                try exchange.with(new: file) { try direct.call(op, try m.with([1: $0])) }
            }
        case .previewImport:
            try m.expect(2)
            importing = (importing.number + 1, 0)
            let mine = importing.number
            let reply = try await opened(m) { direct in try Exchange.inPlace(file) { try direct.call(op, try m.with([1: $0])) } }
            if importing.number == mine { importing.items = Int(clamping: try Message(reply).number(0)) }
            return reply
        case .reveal:
            try m.expect(4)
            let (part, index) = (try m.number(2), try m.number(3))
            return try await approved(op.rawValue, m, item: 1, client, { try PromptText.reveal($0, part, index) }) { try $0.call(op, m) }
        case .oneTimeCode:
            try m.expect(3)
            let now = try m.with([2: .number(unixTime)]) // ours, so that nobody collects codes for later
            return try await approved(op.rawValue, m, item: 1, client, { try PromptText.reveal($0, 4, 0) }) { try $0.call(op, now) }
        case .edit:
            try m.expect(5)
            let patch = try m.list(4)
            try patch.expect(8)
            // Names too: the owner knows an item in every later question by nothing else.
            return try await approved(op.rawValue, m, item: 2, base: 3, client, { try PromptText.edit($0, patch) }) { try $0.call(op, m) }
        case .delete:
            try m.expect(4)
            return try await approved(op.rawValue, m, item: 2, base: 3, client, PromptText.delete) { try $0.call(op, m) }
        case .cancelRotation:
            return try await approved(op.rawValue, m, client, PromptText.cancelRotation) { try $0.call(op, m) }
        case .commitImport:
            guard importing.items > 0 else { throw Failure.notFound }
            return try await approved(op.rawValue, m, client, PromptText.commitImport(importing.items)) { try $0.call(op, m) }
        }
    }

    private var unixTime: UInt64 { UInt64(max(0, time().timeIntervalSince1970)) }

    private static func reply(_ values: Value...) -> Data {
        var out = [UInt8]()
        Value.list(values).write(to: &out)
        return Data(wiping: out)
    }

    // MARK: Opening

    private var canWatch: Bool { around.screenLocked == false && around.idle != nil }

    private var touchWorks: Bool {
        if let e = enrolment, !e.isGood(touch, now: clock()) { endEnrolment() }
        return enrolment != nil && canWatch
    }

    private func look(again: Bool) async throws -> Data {
        await closing?.value
        let works = touchWorks
        // Opening afresh would also end Touch ID, so a vault that can use it is left alone.
        if open == nil && (handle == nil || again && enrolment == nil) { try await openFolder() } else {
            try await onQueue {} // if the vault is stuck, the window must find out here, where it does not wait for ever
        }
        let change = news.map { op, result -> Value in
            let (code, finished): (Int32, Bool) = switch result {
            case .success(let finished): (0, finished)
            case .failure(let f): (f.rawValue, false)
            }
            return .list([.number(UInt64(op.rawValue)), .number(UInt64(code)), .flag(finished)])
        }
        return Self.reply(.number(situation.rawValue), .flag(works), .maybe(open.map { .number($0.session) }), .maybe(change))
    }

    private func openFolder() async throws {
        let (engine, folder, group, old) = (engine, folder, group, handle)
        (handle, examined) = (nil, false)
        let (new, found) = try await onQueue {
            if let old { _ = try? engine.call(old, .close, .of()) }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let place = folder.appending(path: "vault", directoryHint: .notDirectory).path(percentEncoded: false)
            let r = try Message(try engine.call(0, .open, .of(.text(place), .text(group))))
            guard let s = Situation(rawValue: try r.number(1)) else { throw BadMessage() }
            return (try r.number(0), s)
        }
        if let other = handle { queue.async { _ = try? engine.call(other, .close, .of()) } } // asked for twice at once
        (handle, situation) = (new, found)
    }

    private func unlock(_ m: Message, _ client: UUID) async throws -> Data {
        try m.expect(2)
        switch try m.number(0) {
        case 1:
            let (reply, before) = try await enter(client) { try $0.call(.unlockEnrolling, try m.with(only: 1..<2)) }
            let r = try Message(reply)
            var secret = try r.data(2)
            defer { secret.resetBytes(in: 0..<secret.count) }
            // Without Touch ID the password goes on working, so this is no failure.
            if before == locks { enrolment = try? Enrolment(secret, touch, now: clock()) }
            return Self.reply(.number(try r.number(0)), .number(try r.number(1)))
        case 2:
            let (reply, _) = try await enter(client) { try $0.call(.unlock, m) }
            endEnrolment()
            return reply
        default:
            throw Failure.badRequest
        }
    }

    private func unlockByTouch(_ client: UUID) async throws -> Data {
        let before = locks
        await closing?.value
        guard before == locks else { throw Failure.sessionExpired }
        guard open == nil else { throw Failure.alreadyExists }
        guard touchWorks, let e = enrolment else { throw Failure.passwordNeeded }
        do {
            let (opened, until) = try await ask(client) { try await e.open($0, PromptText.unlock) }
            var secret = opened
            defer { secret.resetBytes(in: 0..<secret.count) }
            guard before == locks, clients[client] != nil else { throw Failure.sessionExpired }
            let request = Message.of(.bytes(secret))
            return try await enter(client) { [clock] direct in
                guard clock() < until else { throw Failure.notConfirmed }
                return try direct.call(.unlockDevice, request)
            }.reply
        } catch Failure.notFound {
            endEnrolment() // the vault has forgotten its half
            throw Failure.passwordNeeded
        } catch let f as Failure {
            throw f
        } catch PromptEnd.withdrawn {
            throw Failure.notConfirmed
        } catch {
            // A wrong finger, or a key that no longer works because the fingers changed.
            enrolment?.countFailure()
            throw touchWorks ? Failure.notConfirmed : .passwordNeeded
        }
    }

    /// Opens the vault, unless something asked to lock while it was being opened.
    private func enter(_ client: UUID, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> (reply: Data, before: Int) {
        guard canWatch else { throw Failure.cannotWatch }
        if open != nil { lock() }
        let before = locks // before waiting: another lock may come meanwhile
        await closing?.value
        guard before == locks else { throw Failure.sessionExpired }
        guard canWatch else { throw Failure.cannotWatch }
        let reply: Data
        do { reply = try await vault(work) } catch let f as Failure {
            // This vault is not to be trusted any more, so neither is what would open it quickly.
            if [.rollbackRejected, .integrityFailure, .anchorMissing, .unsupportedFormat, .resourceLimit].contains(f) { endEnrolment() }
            throw f
        }
        let r = try Message(reply)
        guard before == locks, clients[client] != nil, canWatch else {
            lock() // also after a lock: that one may have reached the vault before it opened
            await closing?.value
            throw Failure.sessionExpired
        }
        (open, examined, news) = (Open(session: try r.number(0)), false, nil)
        (lastPresence, lastCheck) = (clock(), clock())
        return (reply, before)
    }

    private func endEnrolment() {
        guard enrolment != nil else { return }
        enrolment = nil
        if let handle { queue.async { [engine] in _ = try? engine.call(handle, .forgetDevice, .of()) } }
    }

    // MARK: Whole vaults

    /// Leaves another vault in use, and locked. `text` asks first if one that works is given up for it.
    private func replace(_ op: Op, _ m: Message, asking text: String?, _ client: UUID, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        guard open == nil else { throw Failure.alreadyExists }
        let before = locks
        await closing?.value
        guard before == locks else { throw Failure.sessionExpired }
        let reply: Data
        do {
            if let text {
                let (_, until) = try await present(client, text)
                guard before == locks, clients[client] != nil else { throw Failure.sessionExpired }
                reply = try await vault { [clock] direct in
                    guard clock() < until else { throw Failure.notConfirmed }
                    return try work(direct)
                }
            } else {
                reply = try await vault(work)
            }
        } catch let f as Failure {
            if [.checkpointUnavailable, .indeterminate].contains(f) {
                endEnrolment() // the new vault may be in use already; without this the next look opens it afresh
                if clients[client] == nil { news = (op, .failure(f)) }
            }
            throw f
        }
        endEnrolment()
        (situation, examined, news) = (.ready, false, clients[client] == nil ? (op, .success(true)) : nil)
        return reply
    }

    /// Goes on during a lock, so its result is told whatever happened meanwhile.
    private func changeKeys(_ op: Op, _ m: Message, _ client: UUID) async throws -> Data {
        guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
        let result: Result<Data, any Error>
        do {
            result = .success(try await vault(op, m))
            endEnrolment()
        } catch { result = .failure(error) }
        // Past its first checks a replacement always ends locked, also when it failed.
        if self.open?.session == open.session, (try? await vault(.state, .of(.number(open.session)))) == nil {
            endEnrolment()
            lock()
        }
        if self.open?.session != open.session || clients[client] == nil {
            news = (op, result.flatMap { d in Result { try Message(d).number(0) == 1 } }.mapError { $0 as? Failure ?? .indeterminate })
        }
        return try result.get()
    }

    // MARK: Passing on

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result(catching: work)) } }
    }

    private func vault(_ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        guard let handle else { throw Failure.busy }
        let direct = Direct(engine: engine, handle: handle)
        return try await onQueue { try work(direct) }
    }
    private func vault(_ op: Op, _ m: Message) async throws -> Data { try await vault { try $0.call(op, m) } }

    /// For what belongs to one unlock, which every such request names first.
    private func opened(_ m: Message, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
        do {
            let reply = try await vault(work)
            guard self.open?.session == open.session else { throw Failure.sessionExpired }
            return reply
        } catch Failure.sessionExpired {
            if self.open?.session == open.session { lock() } // the vault closed by itself
            throw Failure.sessionExpired
        }
    }

    // MARK: Asking the owner

    private func ask<T>(_ client: UUID, _ show: @MainActor (any Prompt) async throws -> T) async throws -> (T, until: ContinuousClock.Instant) {
        // It may have left before there was a question to withdraw.
        guard clients[client] != nil else { throw Failure.sessionExpired }
        return try await gate.ask(client, .app, show)
    }

    private func present(_ client: UUID, _ text: String) async throws -> (Void, until: ContinuousClock.Instant) {
        do { return try await ask(client) { try await $0.confirm(text) } } catch let f as Failure { throw f } catch { throw Failure.notConfirmed }
    }

    /// What the owner says yes to. The answer counts for exactly this, once.
    private struct Approval: Equatable {
        let client: UUID
        let op: UInt32
        let session: UInt64
        let locks: Int
        let importing: Int
        let item: Item?
    }

    private func approved(
        _ op: UInt32, _ m: Message, item at: Int? = nil, base: Int? = nil, _ client: UUID,
        _ text: (Item) throws -> String, _ work: @escaping @Sendable (Direct) throws -> Data
    ) async throws -> Data {
        try await approved(op, m, item: at, base: base, client, asking: { try text(try $0.orThrow()) }, work)
    }
    private func approved(_ op: UInt32, _ m: Message, _ client: UUID, _ text: String, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        try await approved(op, m, item: nil, base: nil, client, asking: { _ in text }, work)
    }

    private func approved(
        _ op: UInt32, _ m: Message, item at: Int?, base: Int?, _ client: UUID,
        asking text: (Item?) throws -> String, _ work: @escaping @Sendable (Direct) throws -> Data
    ) async throws -> Data {
        guard let open, try m.number(0) == open.session, let handle else { throw Failure.sessionExpired }
        let direct = Direct(engine: engine, handle: handle)
        let id = try at.map(m.data)
        let item = try await onQueue { try id.map { try direct.item(open.session, $0) } }
        if let base, try m.data(base) != item?.revision { throw Failure.revisionConflict }
        func now() -> Approval {
            Approval(client: client, op: op, session: self.open?.session ?? 0, locks: locks, importing: importing.number, item: item)
        }
        let asked = now()
        guard asked.session == open.session else { throw Failure.sessionExpired }
        let until: ContinuousClock.Instant
        do {
            until = try await present(client, try text(item)).until
            guard clients[client] != nil, now() == asked else { throw Failure.notConfirmed }
        } catch Failure.notConfirmed where now().locks != asked.locks {
            throw Failure.sessionExpired
        }
        lastPresence = clock()
        return try await opened(m) { [clock] direct in
            // In the same turn of the queue as the work itself, so nothing fits in between.
            if let id, try direct.item(open.session, id) != item { throw Failure.revisionConflict }
            guard clock() < until else { throw Failure.notConfirmed }
            return try work(direct)
        }
    }

    private func copy(_ m: Message, _ client: UUID) async throws -> Data {
        let (part, index, now) = (try m.number(2), try m.number(3), unixTime)
        let reply = try await approved(AgentOp.copy.rawValue, m, item: 1, client, { try PromptText.copy($0, part, index) }) { direct in
            part == 4 ? try direct.call(.oneTimeCode, try m.with([2: .number(now)], only: 0..<3)) : try direct.call(.reveal, m)
        }
        guard clients[client] != nil, case .text(let text) = try Message(reply).value(0) else { throw Failure.sessionExpired }
        clipboard.put(text, secret: true)
        return Self.reply()
    }
}

private extension Item? {
    func orThrow() throws -> Item {
        guard let self else { throw Failure.notFound }
        return self
    }
}
