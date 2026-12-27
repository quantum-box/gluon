import Foundation
import GluonCore

/// A connected client. Windows get news, nobody gets a decision.
package protocol Listening: AnyObject, Sendable {
    var id: UUID { get }
    /// What its connection was accepted as. Decides what it may ask.
    var program: Program { get }
    @MainActor func ended(_ session: UInt64)
    /// By another client. Whoever shows it as locked would be wrong now, and could not lock it.
    @MainActor func opened()
    @MainActor func showSettings()
}
extension Listening {
    package func showSettings() {}
}

/// Holds the only open vault, and decides on every request whether it may pass.
@MainActor package final class Agent {
    package static let idleLimit = Duration.seconds(10 * 60)
    package static let openLimit = Duration.seconds(8 * 60 * 60)
    private static let checkEvery = Duration.seconds(5)

    private struct Open {
        let session: UInt64
    }
    private struct OpenAlready: Error {}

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
    private var open: Open? { didSet { if (open == nil) != (oldValue == nil) { changed() } } }
    /// A rescue is one step from being done, so leaving the Mac now matters as much as when open.
    private var examined = false
    /// The window whose owner is copying something onto paper, which a lock would make worthless.
    private var paper: UUID?
    package private(set) var rules: Rules {
        didSet {
            keep(rules)
            changed()
        }
    }
    private let keep: @MainActor (Rules) -> Void
    /// After opening, locking and a change of the rules.
    package var changed: @MainActor () -> Void = {}
    private var enrolment: Enrolment?
    /// Counts locks. Whatever began before one is over.
    private var locks = 0
    private var closing: Task<Void, Never>?
    /// Ends when the last request to open the vault has been dealt with.
    private var entering: Task<Void, Never>?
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
        promptLimit: Duration = .seconds(30), clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, time: @escaping @Sendable () -> Date = { Date() },
        rules: Rules = Rules(), keep: @escaping @MainActor (Rules) -> Void = { _ in }
    ) {
        (self.rules, self.keep) = (rules, keep)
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
        if paper == id { paper = nil }
        gate.withdraw(for: id)
    }

    /// For the menu bar.
    package var isOpen: Bool { open != nil }
    package func showSettings() { for c in clients.values where c.program == .app { c.showSettings() } }

    // MARK: Locking

    /// `waiting` returns only when the keys are gone, for when the Mac is about to sleep.
    package func lock(waiting: Bool = false) {
        locks += 1
        gate.withdraw()
        let told = open?.session ?? (examined ? 0 : nil)
        (open, examined, paper, importing.items) = (nil, false, nil, 0)
        if let told { for c in clients.values where c.program == .app { c.ended(told) } }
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
        let limit = paper == nil ? min(.seconds(rules.idleMinutes * 60), Self.idleLimit) : Self.idleLimit
        let idle = around.idle.map { $0 >= limit } ?? true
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

    package func answer(_ op: UInt32, _ request: Data, _ file: FileHandle?, from client: any Listening) async -> (Int32, Data) {
        do {
            return (0, try await run(op, try Message(request), file, client))
        } catch {
            return ((error as? Failure ?? .badRequest).rawValue, Data())
        }
    }

    private func run(_ number: UInt32, _ m: Message, _ file: FileHandle?, _ client: any Listening) async throws -> Data {
        if number == AgentOp.hello.rawValue {
            guard file == nil else { throw Failure.badRequest }
            try m.expect(0)
            return Self.reply(.text(build))
        }
        switch client.program {
        case .app:
            return try await administer(number, m, file, client.id)
        case .autofill, .chromeHost:
            guard let op = FillOp(rawValue: number) else { throw Failure.notAllowed }
            guard file == nil else { throw Failure.badRequest }
            do { return try await fill(op, try Filling(m, op, from: client.program), client) } catch let f as Failure {
                // What is wrong with the vault is for Gluon's own window to say.
                throw Self.toldToBrowsers.contains(f) ? f : .openGluon
            }
        case .agent:
            throw Failure.notAllowed
        }
    }

    private func administer(_ number: UInt32, _ m: Message, _ file: FileHandle?, _ client: UUID) async throws -> Data {
        if let op = AgentOp(rawValue: number) {
            guard file == nil else { throw Failure.badRequest }
            switch op {
            case .hello:
                throw Failure.badRequest // answered above
            case .look:
                try m.expect(1)
                return try await look(again: try m.number(0) == 1)
            case .copy:
                try m.expect(4)
                return try await copy(m, client)
            case .unlockByTouch:
                try m.expect(0)
                return try await openByTouch(client, PromptText.unlock, afresh: true).orThrow().reply
            case .withdraw:
                try m.expect(0)
                gate.withdraw(for: client)
                return Self.reply()
            case .paper:
                try m.expect(1)
                let on = try m.number(0) == 1
                if on, open != nil || examined, clients[client] != nil { paper = client }
                if !on, paper == client { paper = nil }
                return Self.reply()
            case .rules:
                try m.expect(0)
                return Self.reply(.number(UInt64(rules.idleMinutes)), .flag(rules.touch), .flag(rules.menuBar), .flag(touch.fingers?.isEmpty == false))
            case .setRules:
                try m.expect(3)
                let new = try Rules(minutes: try m.number(0), touch: try m.number(1) == 1, menuBar: try m.number(2) == 1)
                return try await set(new, client)
            }
        }
        // No default: a new operation must be judged before it can pass.
        guard let op = Op(rawValue: number) else { throw Failure.notAllowed }
        switch op {
        case .open, .close, .unlockEnrolling, .unlockDevice, .forgetDevice, .siteOrigin, .pageOrigin, .match, .fill:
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
            let before = locks
            let report = try await vault { [exchange] direct in
                try exchange.with(copyOf: file) { try direct.call(op, try m.with([0: $0])) }
            }
            // While locked this is the first step of a restore, and the window keeps what opens the file.
            if open == nil, before == locks { examined = true }
            return report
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
            // Ours, so that nobody collects codes for later, and of the moment of the yes, or it could be over.
            return try await approved(op.rawValue, m, item: 1, client, { try PromptText.reveal($0, 4, 0) }) { [time] in
                try $0.call(op, try m.with([2: .number(Self.unixTime(time()))]))
            }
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

    /// Asks before the vault stays open longer or opens more easily than the owner had chosen.
    private func set(_ new: Rules, _ client: UUID) async throws -> Data {
        let (old, before) = (rules, locks)
        if old.isLooser(in: new) {
            _ = try await present(client, PromptText.rules(old, new))
            guard clients[client] != nil, rules == old, before == locks else { throw Failure.notConfirmed }
        }
        rules = new
        if !new.touch { endEnrolment() }
        return Self.reply()
    }

    private nonisolated static func unixTime(_ now: Date) -> UInt64 { UInt64(max(0, now.timeIntervalSince1970)) }

    private static func reply(_ values: Value...) -> Data {
        var out = [UInt8]()
        Value.list(values).write(to: &out)
        return Data(wiping: out)
    }

    // MARK: Opening

    private var canWatch: Bool { around.screenLocked == false && around.idle != nil }

    private var touchWorks: Bool {
        if enrolment?.state(touch, now: clock()) == .over { endEnrolment() }
        return touchReady
    }
    /// Changes nothing, for clients who only want to know.
    private var touchReady: Bool { enrolment?.state(touch, now: clock()) == .good && canWatch }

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
            if before == locks, rules.touch { enrolment = try? Enrolment(secret, touch, now: clock()) }
            return Self.reply(.number(try r.number(0)), .number(try r.number(1)))
        case 2:
            let (reply, _) = try await enter(client) { try $0.call(.unlock, m) }
            endEnrolment()
            return reply
        default:
            throw Failure.badRequest
        }
    }

    /// Returns also until when this yes counts, for a client whose question said what comes next. Another
    /// program may open the vault meanwhile. Then it is opened `afresh`, or the answer is nil: this yes
    /// opened nothing, and nothing may follow from it.
    private func openByTouch(_ client: UUID, _ text: String, afresh: Bool) async throws -> (reply: Data, until: ContinuousClock.Instant)? {
        let before = locks
        await closing?.value
        guard before == locks else { throw Failure.sessionExpired }
        if !afresh, open != nil { return nil }
        guard touchWorks, let e = enrolment else { throw Failure.passwordNeeded }
        do {
            let (opened, until) = try await ask(client) { try await e.open($0, text) }
            var secret = opened
            defer { secret.resetBytes(in: 0..<secret.count) }
            guard before == locks, clients[client] != nil else { throw Failure.sessionExpired }
            let request = Message.of(.bytes(secret))
            let reply = try await enter(client, afresh: afresh) { [clock] direct in
                guard clock() < until else { throw Failure.notConfirmed }
                return try direct.call(.unlockDevice, request)
            }.reply
            return (reply, until)
        } catch is OpenAlready {
            return nil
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
    private func enter(_ client: UUID, afresh: Bool = true, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> (reply: Data, before: Int) {
        // One at a time: the vault would silently end the session of whoever came just before.
        let (ahead, asked) = (entering, locks)
        let (done, finish) = AsyncStream<Never>.makeStream()
        entering = Task { for await _ in done {} }
        defer { finish.finish() }
        await ahead?.value
        guard asked == locks else { throw Failure.sessionExpired }
        if !afresh, open != nil { throw OpenAlready() }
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
        for c in clients.values where c.program == .app && c.id != client { c.opened() }
        return (reply, before)
    }

    private func endEnrolment() {
        guard enrolment != nil else { return }
        enrolment = nil
        if let handle { queue.async { [engine] in _ = try? engine.call(handle, .forgetDevice, .of()) } }
    }

    // MARK: Filling in pages

    private static let toldToBrowsers: [Failure] = [
        .badRequest, .notAllowed, .badPage, .notFound, .chooseOne, .revisionConflict, .sessionExpired, .notConfirmed, .promptOpen, .tooManyCancels,
    ]

    private func fill(_ op: FillOp, _ f: Filling, _ client: any Listening) async throws -> Data {
        let page = try f.origin()
        switch op {
        case .find:
            guard let open else { return Self.reply(.number((touchReady ? Ready.locked : .openGluon).rawValue), .list([])) }
            let found = try await candidates(f, open.session)
            // Chrome's extension runs beside every page, so it learns only that there is something. The
            // other one shows the names in macOS's own window, which the owner opened and no page can read.
            let shown = client.program == .autofill ? found.map {
                Value.list([.bytes($0.id), .text(PromptText.clean($0.title)), .text(PromptText.clean($0.username))])
            } : []
            return Self.reply(.number((found.isEmpty ? Ready.nothing : .yes).rawValue), .list(shown))
        case .fill:
            return try await fill(f, page, client)
        }
    }

    private func fill(_ f: Filling, _ page: Page, _ client: any Listening) async throws -> Data {
        var opened: (reply: Data, until: ContinuousClock.Instant)?
        if open == nil {
            do { opened = try await openByTouch(client.id, PromptText.unlock(for: f, page, from: client.program), afresh: false) }
            catch Failure.passwordNeeded { throw Failure.openGluon }
        }
        guard let session = try opened.map({ try Message($0.reply).number(0) }) ?? open?.session else { throw Failure.sessionExpired }
        let found = try await candidates(f, session)
        let one = try await pick(found, f, page, client, session)
        // The vault compares the item, its revision and the page once more in the call that releases it.
        let release: @Sendable (Direct) throws -> Data = { [time] in try $0.call(.fill, f.request(session, one, at: Self.unixTime(time()))) }
        // The owner has just said yes to this page, and there was nothing else to know but the item's name.
        if let until = opened?.until, found.count == 1, page.addressKnown, one.saved == page.origin {
            guard clients[client.id] != nil else { throw Failure.sessionExpired }
            return try await self.opened(.of(.number(session))) { [clock] direct in
                guard clock() < until else { throw Failure.notConfirmed }
                return try release(direct)
            }
        }
        let item = Message.of(.number(session), .bytes(one.id), .bytes(one.revision))
        return try await approved(FillOp.fill.rawValue, item, item: 1, base: 2, client.id, { _ in PromptText.fill(one, f, page, from: client.program) }, release)
    }

    private func candidates(_ f: Filling, _ session: UInt64) async throws -> [Candidate] {
        try Candidate.read(try await opened(.of(.number(session))) { try $0.call(.match, f.request(session)) })
    }

    /// The choice is only a hint. What follows names the item, and the vault compares it with the page.
    private func pick(_ found: [Candidate], _ f: Filling, _ page: Page, _ client: any Listening, _ session: UInt64) async throws -> Candidate {
        guard !found.isEmpty else { throw Failure.notFound }
        if let item = f.item {
            guard let one = found.first(where: { $0.id == item }) else { throw Failure.notFound }
            return one
        }
        if found.count == 1 { return found[0] }
        guard client.program == .chromeHost else { throw Failure.chooseOne }
        do {
            let (text, names) = (PromptText.choose(f, page, from: client.program), found.map { PromptText.choice($0, page) })
            let (at, _) = try await ask(client.id) { try await $0.choose(text, from: names) }
            guard found.indices.contains(at) else { throw Failure.notConfirmed }
            return found[at]
        } catch {
            if open?.session != session { throw Failure.sessionExpired }
            throw error as? Failure ?? .notConfirmed
        }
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
        guard let program = clients[client]?.program else { throw Failure.sessionExpired }
        return try await gate.ask(client, program, show)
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
        let (part, index) = (try m.number(2), try m.number(3))
        let reply = try await approved(AgentOp.copy.rawValue, m, item: 1, client, { try PromptText.copy($0, part, index) }) { [time] direct in
            part == 4 ? try direct.call(.oneTimeCode, try m.with([2: .number(Self.unixTime(time()))], only: 0..<3)) : try direct.call(.reveal, m)
        }
        guard clients[client] != nil, case .text(let text) = try Message(reply).value(0) else { throw Failure.sessionExpired }
        clipboard.put(text, secret: true)
        return part == 4 ? Self.reply(.number(try Message(reply).number(1))) : Self.reply()
    }
}

private extension Optional {
    func orThrow() throws -> Wrapped {
        guard let self else { throw Failure.notFound }
        return self
    }
}
