import Foundation
import GluonCore

/// A connected client. Windows get news, nobody gets a decision.
package protocol Listening: AnyObject, Sendable {
    var id: UUID { get }
    /// What its connection was accepted as. Decides what it may ask.
    var program: Program { get }
    var caller: CallerChain { get }
    @MainActor func ended(_ session: UInt64)
    /// By another client. Whoever shows it as locked would be wrong now, and could not lock it.
    @MainActor func opened()
    /// Another client saved something in the open vault.
    @MainActor func changed()
    @MainActor func showSettings()
    @MainActor func showQuick()
}
extension Listening {
    package func showSettings() {}
    package func showQuick() {}
}

/// Holds the only open vault, and decides on every request whether it may pass.
@MainActor package final class Agent {
    package static let idleLimit = Duration.seconds(10 * 60)
    package static let openLimit = Duration.seconds(8 * 60 * 60)
    private static let checkEvery = Duration.seconds(5)

    private struct Open {
        let session: UInt64
        /// By the password, or by Touch ID or a passkey, which the password had set up. Not by the recovery code.
        let byPassword: Bool
        let since: ContinuousClock.Instant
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
    /// One request at a time, so nothing changes between a check and what it allowed. Only locking goes past it,
    /// and the search of an answer, which looks at nothing in the vault.
    private let queue = DispatchQueue(label: "vault", qos: .userInitiated)

    private var clients: [UUID: any Listening] = [:]
    private var handle: UInt64?
    private var situation = Situation.nothingYet
    private var open: Open? { didSet { if (open == nil) != (oldValue == nil) { changed() } } }
    /// A rescue is one step from being done, so leaving the Mac now matters as much as when open.
    private var examined = false
    /// The window whose owner is about to keep a new code, which a lock would make worthless.
    private var paper: UUID?
    /// The window that shows the code for the phone.
    private var pairing: UUID?
    package private(set) var rules: Rules {
        didSet {
            keep(rules)
            changed()
        }
    }
    private let keep: @MainActor (Rules) -> Void
    private let trust: (any TrustKeeping)?
    /// Nil if this build has no way to a phone.
    private let phone: PhoneLine?
    private let phoneLimit: Duration
    /// Nil if this build knows no sync server.
    private let syncer: Syncer?
    private let leaks: Leaks?
    /// Nil if this build has no domain for a passkey.
    private let own: OwnPasskeys?
    private var phoneHalf: PhoneHalf?
    /// After opening, locking and a change of the rules.
    package var changed: @MainActor () -> Void = {}
    private var enrolment: Enrolment?
    /// Counts locks. Whatever began before one is over.
    private var locks = 0
    private var closing: Task<Void, Never>?
    /// Ends when the last request to open the vault has been dealt with.
    private var entering: Task<Void, Never>?
    /// Ends when a change of keys is over and `news` tells how, if it has to.
    private var changing: Task<Void, Never>?
    /// Looking at the disk afresh. Meanwhile there is no `handle`, and whoever needs one waits.
    private var reopening: Task<Void, any Error>?
    private var lastPresence: ContinuousClock.Instant
    private var lastCheck: ContinuousClock.Instant
    /// How a change of keys ended, if a window may not have heard it. Kept until the vault opens, because
    /// the owner must know which password counts.
    private var news: (op: Op, result: Result<Bool, Failure>)?
    /// The import that was looked at last. A later one ends the approval of the one before it.
    private var importing = (number: 0, items: 0)
    /// What programs outside asked for, the latest last. Never written down.
    private var uses: [Use] = []
    private static let usesKept = 200
    private let started: ContinuousClock.Instant
    private let courier: Courier
    /// None makes no backups.
    private let keeper: Keeper?
    /// Requests to servers that are on their way, each with the client that asked.
    private var sending: [UUID: (client: UUID, task: Task<Courier.Trip, Never>?)] = [:]
    static let sendingMax = 8
    /// The owner pressed the button in Chrome's toolbar and looks for an item in Gluon's window. One at a time.
    private struct Search {
        let client: UUID
        /// Nil where there is nothing to fill in.
        let place: (filling: Filling, page: Page)?
        let chosen: CheckedContinuation<Data?, Never>
    }
    private var search: Search?
    /// Brings that window onto the screen. The menu bar knows how.
    package var openSearch: @MainActor () -> Void = {}
    /// Messages to the SSH agent that wait for the vault. Each may take long, and anybody can send them.
    private var signing = 0
    static let signingMax = 8

    /// `folder` and `group` are ours to choose. No request can name either.
    package init(
        folder: URL, group: String, build: String, engine: any VaultEngine, touch: any Touch, around: any Surroundings, clipboard: any Clipboard,
        courier: Courier = Courier(), promptLimit: Duration = .seconds(30), clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, time: @escaping @Sendable () -> Date = { Date() },
        rules: Rules = Rules(), keep: @escaping @MainActor (Rules) -> Void = { _ in },
        trust: (any TrustKeeping)? = nil,
        keeper: Keeper? = nil,
        // Shorter than the two minutes that programs like to wait for a command.
        phone: PhoneLine? = nil, phoneLimit: Duration = .seconds(100),
        syncer: Syncer? = nil,
        leaks: Leaks? = nil,
        own: OwnPasskeys? = nil
    ) {
        (self.leaks, self.own) = (leaks, own)
        var rules = rules
        rules.asks = trust?.load() != true
        self.trust = trust
        (self.rules, self.keep, self.keeper, self.phone, self.phoneLimit, self.syncer) = (rules, keep, keeper, phone, phoneLimit, syncer)
        (self.folder, self.group, self.build, self.engine, self.touch) = (folder, group, build, engine, touch)
        (self.around, self.clipboard, self.courier, self.clock, self.time) = (around, clipboard, courier, clock, time)
        (lastPresence, lastCheck, started) = (clock(), clock(), clock())
        exchange = Exchange(in: folder)
        gate = Gate(touch, limit: promptLimit, clock: clock)
        around.onLeaving { [weak self] in self?.lock(waiting: true) }
        keeper?.changed = { [weak self] in self?.tellWindows() }
        syncer?.changed = { [weak self] in self?.tellWindows() }
    }

    private func tellWindows() { for c in clients.values where c.program == .app { c.changed() } }

    package func joined(_ c: any Listening) { clients[c.id] = c }
    /// Quitting the app does not lock, but nobody is left to get an answer.
    package func left(_ id: UUID) {
        let program = clients.removeValue(forKey: id)?.program
        // Without a window nobody can choose any more.
        if search?.client == id || program == .app && !clients.values.contains(where: { $0.program == .app }) { endSearch() }
        if paper == id { paper = nil }
        if pairing == id { phone?.stopPairing() }
        syncer?.part(id)
        gate.withdraw(for: id)
        for s in sending.values where s.client == id { s.task?.cancel() }
    }

    /// For the menu bar.
    package var isOpen: Bool { open != nil }
    package func showSettings() { for c in clients.values where c.program == .app { c.showSettings() } }
    package func showQuick() { for c in clients.values where c.program == .app { c.showQuick() } }

    // MARK: Locking

    /// `waiting` returns only when the keys are gone, for when the Mac is about to sleep.
    package func lock(waiting: Bool = false) {
        locks += 1
        gate.withdraw()
        phone?.stopPairing()
        syncer?.stop()
        for s in sending.values { s.task?.cancel() }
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
        if let open, let handle { keeper?.tend(Direct(engine: engine, handle: handle), open.session, proven: open.byPassword, now: now, time) }
        if let open { syncer?.tend(open.session, now: now, toVault(open.session)) }
    }

    /// The way from the syncer to the vault, for as long as it is open.
    private func toVault(_ session: UInt64) -> Syncer.Ask {
        { [weak self] op, values in
            guard let self else { throw Failure.sessionExpired }
            let m = try Message(list: [.number(session)] + values)
            return try await self.opened(m) { try $0.call(op, m) }
        }
    }
    /// The other devices should have what was just changed here.
    private func hurrySync() {
        guard let open, let syncer else { return }
        syncer.hurry()
        syncer.tend(open.session, now: clock(), toVault(open.session))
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
            let reply = try await run(op, try Message(request), file, client)
            if Self.changes.contains(op) { hurrySync() }
            return (0, reply)
        } catch {
            return ((error as? Failure ?? .badRequest).rawValue, Data())
        }
    }

    /// What others may want to have. Rules stay on this Mac.
    private static let changes: Set<UInt32> = Set([Op.add, .edit, .arrange, .addFile, .removeFile, .duplicate, .emptyTrash, .keepMade, .delete, .makeSshKey, .commitImport, .syncFound, .syncRemove, .syncChoose, .syncSettle, .shareItem, .shareFollow, .shareForget, .nameVault, .dropVault].map(\.rawValue) + [FillOp.createPasskey, .save, .made].map(\.rawValue))

    private func run(_ number: UInt32, _ m: Message, _ file: FileHandle?, _ client: any Listening) async throws -> Data {
        if number == AgentOp.hello.rawValue {
            guard file == nil else { throw Failure.badRequest }
            try m.expect(0)
            return Self.reply(.text(build))
        }
        switch client.program {
        case .app:
            return try await administer(number, m, file, client.id)
        case .autofill, .chromeHost, .safari:
            guard let op = FillOp(rawValue: number) else { throw Failure.notAllowed }
            guard file == nil else { throw Failure.badRequest }
            do { return try await fill(op, m, client) } catch let f as Failure {
                // What is wrong with the vault is for Gluon's own window to say.
                throw Self.toldToBrowsers.contains(f) ? f : .openGluon
            }
        case .cli:
            guard let op = CliOp(rawValue: number) else { throw Failure.notAllowed }
            guard file == nil else { throw Failure.badRequest }
            do {
                return switch op {
                case .read: try await read(m, client)
                case .http: try await http(m, client)
                }
            } catch let f as Failure where [.noAnswer, .answerWithheld].contains(f) { throw f } catch {
                // Also for a message that makes no sense: nothing here may tell what exists.
                throw Failure.notGiven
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
            case .ownPasskey:
                try m.expect(0)
                return Self.reply(.maybe(own.map { .text($0.domain) }), .maybe(try await ownPasskey()))
            case .ownPasskeyNew:
                guard own != nil else { throw Failure.notAllowed }
                return try await opened(m) { try $0.call(.ownPasskeyNew, m) }
            case .ownPasskeyKeep:
                guard let own else { throw Failure.notAllowed }
                // Nothing else is asked: the password was typed for it, and macOS has asked for the passkey.
                let box = try await opened(m) { try $0.call(.ownPasskeyKeep, m) }
                try own.store.save(try Message(box).data(0))
                return Self.reply()
            case .unlockByPasskey:
                try m.expect(1)
                guard let box = own?.store.load() else { throw Failure.passwordNeeded }
                let request = Message.of(try m.value(0), .bytes(box))
                return try await openEnrolling(client) { try $0.call(.unlockOwnPasskey, request) }
            case .ownPasskeyRemove:
                try m.expect(0)
                try own?.store.remove()
                return Self.reply()
            case .activity:
                try m.expect(1)
                guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
                var out = [UInt8]()
                Value.list(uses.reversed().map(\.value)).write(to: &out)
                return Data(wiping: out)
            case .suggestions:
                try m.expect(1)
                return try await opened(m) { [quiet = rules.quiet] in Self.reply(.list(try $0.suggestions(try m.number(0), without: quiet).map(\.value))) }
            case .leaks:
                try m.expect(1)
                guard let leaks else { throw Failure.notAllowed }
                let found = try await leaks.find(toVault(try m.number(0)))
                return Self.reply(.list(found.map(Value.bytes)))
            case .quietSpaces:
                try m.expect(1)
                return try await opened(m) { [quiet = rules.quiet] in
                    Self.reply(.list(try VaultClient($0).spaces(.init(number: try m.number(0))).map(\.id).filter(quiet.contains).map(Value.text)))
                }
            case .setQuietSpace:
                try m.expect(3)
                guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
                let name = try m.text(1)
                guard Shelf.takes(name) else { throw Failure.badRequest }
                rules.quiet.set(name, try m.number(2) == 1)
                return Self.reply()
            case .shareMany:
                return try await shareMany(op, m, client)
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
                return Self.reply(.number(UInt64(rules.idleMinutes)), .flag(rules.touch), .flag(rules.menuBar), .number(UInt64(rules.quick.rawValue)), .flag(rules.asks), .flag(touch.fingers?.isEmpty == false))
            case .setRules:
                try m.expect(5)
                var new = try Rules(minutes: try m.number(0), touch: try m.number(1) == 1, menuBar: try m.number(2) == 1, quick: try m.number(3), asks: try m.number(4) == 1)
                new.quiet = rules.quiet // chosen elsewhere
                return try await set(new, client)
            case .backups:
                try m.expect(0)
                guard let keeper else { throw Failure.notFound }
                return Self.reply(keeper.state(openFor: open.map { clock() - $0.since }, time()).value)
            case .setBackupFolder:
                try m.expect(1)
                guard let keeper else { throw Failure.notFound }
                try await keeper.use(try m.text(0), vault: folder)
                return Self.reply()
            case .phone:
                try m.expect(0)
                return Self.reply(.flag(phone != nil), .maybe(phone?.phone.map { .text($0.name) }), .flag(phoneHalf?.isGood(now: clock()) == true))
            case .startPairing:
                try m.expect(0)
                guard let phone else { throw Failure.noPhone }
                guard open != nil else { throw Failure.sessionExpired }
                pairing = client
                return Self.reply(.text(try await phone.start()))
            case .phoneThere:
                try m.expect(0)
                guard let phone, pairing == client else { return Self.reply(.flag(false)) }
                return Self.reply(.flag(await phone.isGreeted()))
            case .finishPairing:
                try m.expect(0)
                guard let phone, pairing == client else { throw Failure.noPhone }
                let new = try await phone.greeting()
                _ = try await present(client, PromptText.pair(new.name))
                guard clients[client] != nil, open != nil, phone.isPairing(new) else { throw Failure.notConfirmed }
                try phone.keep(new)
                return Self.reply()
            case .removePhone:
                try m.expect(0)
                phoneHalf = nil
                try phone?.remove()
                return Self.reply()
            case .searched:
                try m.expect(1)
                guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
                guard let place = search?.place else { return Self.reply(.list([])) }
                let found = try await candidates(place.filling, open.session)
                return Self.reply(.maybe(.list([.text(PromptText.place(place.page)), .list(found.map { .bytes($0.id) })])))
            case .fillSearched:
                try m.expect(2)
                let item = try m.data(1)
                guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
                guard search?.place != nil else { throw Failure.notConfirmed } // the page has gone
                endSearch(item)
                return Self.reply()
            case .endSearch:
                try m.expect(0)
                endSearch()
                return Self.reply()
            case .sync, .syncInvite, .syncHint, .syncMeet, .syncAdmit, .syncJoin, .syncConfirm, .syncPart, .share, .shareInvite, .shareMeet, .shareJoin, .shareKeep,
                 .syncKeyNew, .syncKeyMake, .syncKeyShow, .syncKeyEnter:
                return try await meet(op, m, client)
            }
        }
        // No default: a new operation must be judged before it can pass.
        guard let op = Op(rawValue: number) else { throw Failure.notAllowed }
        switch op {
        case .open, .close, .unlockEnrolling, .unlockDevice, .forgetDevice, .siteOrigin, .pageOrigin, .match, .fill,
             .passkeyCheck, .passkeyMatch, .passkeySign, .passkeyPlan, .passkeyCreate, .sshAnswer, .ruleCheck, .httpPrepare, .httpCheck, .locate, .keepBackup, .unlockKeeping, .unlockKept,
             .syncState, .syncRequest, .syncAnswered, .syncStep, .syncInvite, .syncApplicant, .syncAdmit, .syncJoin, .syncJoined, .syncConfirm,
             .shareState, .shareGreet, .shareGreeted, .shareAnswer, .shareAnswered, .shareKeep, .passwordHint, .passwordFits,
             .spareState, .spareNew, .spareMake, .spareShow, .spareEnter, .spareRequest, .spareAnswered,
             .ownPasskeyNew, .ownPasskeyKeep, .ownPasskeyWanted, .unlockOwnPasskey,
             .leakPrefixes, .leakCount: // the agent asks these itself, as `leaks`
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
        // Taking a rule away asks nothing: stopping must be easy. Nor does dropping a vault, as nothing in it is lost.
        case .state, .list, .shelves, .review, .files, .add, .duplicate, .keepMade, .listMade, .makeSshKey, .vaults, .nameVault, .dropVault, .removeRule, .prepareRecovery, .prepareRotation:
            return try await opened(m) { try $0.call(op, m) }
        case .confirmRecovery, .rotate:
            return try await changeKeys(op, m, client)
        case .backup:
            try m.expect(4)
            return try await opened(m) { [exchange] direct in
                try exchange.with(new: file) { try direct.call(op, try m.with([1: $0])) }
            }
        case .addFile:
            try m.expect(6)
            return try await opened(m) { direct in try Exchange.inPlace(file) { try direct.call(op, try m.with([5: $0])) } }
        case .saveFile:
            try m.expect(4)
            return try await shown(op.rawValue, m, client, PromptText.saveFile) { [exchange] direct in
                try exchange.with(new: file) { try direct.call(op, try m.with([3: $0])) }
            }
        case .removeFile:
            try m.expect(4)
            return try await approved(op.rawValue, m, item: 1, base: 2, client, PromptText.removeFile) { try $0.call(op, m) }
        case .previewImport:
            try m.expect(2)
            importing = (importing.number + 1, 0)
            let mine = importing.number
            let reply = try await opened(m) { direct in try Exchange.inPlace(file) { try direct.call(op, try m.with([1: $0])) } }
            if importing.number == mine { importing.items = try Message(reply).list(0).count }
            return reply
        case .reveal:
            try m.expect(4)
            let (part, index) = (try m.number(2), try m.number(3))
            return try await shown(op.rawValue, m, client, { try PromptText.reveal($0, part, index) }) { try $0.call(op, m) }
        case .oneTimeCode:
            try m.expect(3)
            // Ours, so that nobody collects codes for later, and of the moment of the yes, or it could be over.
            return try await shown(op.rawValue, m, client, { try PromptText.reveal($0, 4, 0) }) { [time] in
                try $0.call(op, try m.with([2: .number(Self.unixTime(time()))]))
            }
        case .edit:
            try m.expect(5)
            let patch = try m.list(4)
            try patch.expect(8)
            // Names too: the owner knows an item in every later question by nothing else.
            return try await approved(op.rawValue, m, item: 2, base: 3, client, { try PromptText.edit($0, patch) }) { try $0.call(op, m) }
        case .emptyTrash:
            return try await approved(op.rawValue, m, client, PromptText.emptyTrash) { try $0.call(op, m) }
        case .arrange:
            try m.expect(10)
            // How it is kept is no secret, and can be put back. What is deleted cannot.
            if try m.number(7) == 1 { return try await opened(m) { try $0.call(op, m) } }
            return try await approved(op.rawValue, m, item: 2, base: 3, client, PromptText.forgetEarlier) { try $0.call(op, m) }
        case .delete:
            try m.expect(4)
            return try await approved(op.rawValue, m, item: 2, base: 3, client, PromptText.delete) { try $0.call(op, m) }
        case .setRule:
            try m.expect(5)
            var parts = try Parts(try m.value(4), 4)
            let rule = try Rule(&parts)
            _ = try await vault(.ruleCheck, try m.with(only: 4..<5))
            return try await approved(op.rawValue, m, item: 2, base: 3, client, { try PromptText.allow($0, rule) }) { try $0.call(op, m) }
        case .syncChoices, .shareForget:
            return try await opened(m) { try $0.call(op, m) }
        case .syncLeave: // stopping must be easy
            let reply = try await opened(m) { try $0.call(op, m) }
            syncer?.stop()
            return reply
        case .syncFound:
            guard syncer != nil else { throw Failure.notAllowed }
            return try await approved(op.rawValue, m, client, PromptText.startSync) { try $0.call(op, m) }
        case .syncRemove:
            try m.expect(2)
            // Something else may have to be sent first. The question comes after it, because a yes does not last.
            await flushSync()
            return try await approved(op.rawValue, m, client, PromptText.removeDevice(try m.data(1))) { try $0.call(op, m) }
        case .syncChoose:
            try m.expect(4)
            await flushSync()
            let id = try m.data(1)
            guard let open else { throw Failure.sessionExpired }
            let session = open.session
            let title = try Message(try await opened(.of(.number(session))) { direct in Self.reply(.text((try? direct.item(session, id).title) ?? "")) }).text(0)
            return try await approved(op.rawValue, m, client, PromptText.chooseVersion(title, here: try m.list(3).count == 0)) { try $0.call(op, m) }
        case .syncSettle:
            return try await approved(op.rawValue, m, client, PromptText.trustDevices) { try $0.call(op, m) }
        case .shareItem:
            try m.expect(4)
            // Taking it back must be easy.
            guard let (role, programs) = Sharing.read(try m.number(3)) else { throw Failure.badRequest }
            if role == .none { return try await opened(m) { try $0.call(op, m) } }
            // The name comes from the vault, not from the window.
            guard let open, let person = try await sharing(open.session).person(try m.data(2)) else { throw Failure.notFound }
            return try await approved(op.rawValue, m, item: 1, client, { PromptText.share($0, with: person.name, role, programs: programs) }) { try $0.call(op, m) }
        case .shareFollow:
            try m.expect(2)
            return try await approved(op.rawValue, m, item: 1, client, { PromptText.follow($0) }) { try $0.call(op, m) }
        case .cancelRotation:
            return try await approved(op.rawValue, m, client, PromptText.cancelRotation) { try $0.call(op, m) }
        case .commitImport:
            try m.expect(3)
            let chosen = try m.list(2).count
            guard importing.items > 0 else { throw Failure.notFound }
            guard 1...importing.items ~= chosen else { throw Failure.badRequest }
            return try await approved(op.rawValue, m, client, PromptText.commitImport(chosen)) { try $0.call(op, m) }
        }
    }

    // MARK: Other devices

    private func flushSync() async {
        guard let open, let syncer else { return }
        await syncer.flush(open.session, now: clock(), toVault(open.session))
    }

    private func sharing(_ session: UInt64) async throws -> Sharing {
        var p = try Parts(try await toVault(session)(.shareState, []).withUnsafeBytes { try Value(reading: $0) }, 4)
        return try Sharing(&p)
    }

    /// Several items to one person. What the owner says yes to are exactly these, as many as were named.
    private func shareMany(_ op: AgentOp, _ m: Message, _ client: UUID) async throws -> Data {
        try m.expect(4)
        guard let (role, programs) = Sharing.read(try m.number(2)), role != .none else { throw Failure.badRequest }
        let ids = try Self.ids(try m.list(3))
        guard 1...Sharing.mostItems ~= ids.count, Set(ids).count == ids.count else { throw Failure.badRequest }
        guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
        let to = try m.data(1)
        guard let person = try await sharing(open.session).person(to) else { throw Failure.notFound }
        let names = try await opened(m) { direct in Self.reply(.list(try ids.map { .text(try direct.item(open.session, $0).title) })) }
        let list = try Message(names).list(0), titles = try (0..<list.count).map(list.text)
        let reply = try await approved(op.rawValue, m, client, PromptText.shareMany(titles, with: person.name, role, programs: programs)) { direct in
            // What arrived meanwhile may have turned one into something else.
            guard try ids.map({ try direct.item(open.session, $0).title }) == titles else { throw Failure.revisionConflict }
            for id in ids { _ = try direct.call(.shareItem, .of(.number(open.session), .bytes(id), .bytes(to), .number(Sharing.number(role, programs: programs)))) }
            return Self.reply()
        }
        tellWindows()
        hurrySync()
        return reply
    }

    /// Sync, and how another device is added, or another person. Both sides show six digits. Only after a yes to
    /// the same digits on both does the vault go to a device. A person gets nothing yet.
    private func meet(_ op: AgentOp, _ m: Message, _ client: UUID) async throws -> Data {
        if op == .syncPart {
            try m.expect(0)
            syncer?.part(client)
            return Self.reply()
        }
        try m.expect([.syncKeyMake, .syncKeyEnter].contains(op) ? 3 : [.syncJoin, .shareJoin, .shareKeep].contains(op) ? 2 : 1)
        guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
        guard let syncer else {
            guard op == .sync else { throw Failure.notAllowed } // nor is anybody known
            return Self.reply(SyncState(possible: false).value)
        }
        syncer.begin(open.session)
        let (ask, before) = (toVault(open.session), locks)
        let kind = op.rawValue < AgentOp.share.rawValue ? SyncCode.Kind.device : .person
        func sure(_ text: String) async throws {
            _ = try await present(client, text)
            guard clients[client] != nil, before == locks else { throw Failure.notConfirmed }
            lastPresence = clock()
        }
        func approve(_ text: (String) -> String) async throws {
            let digits = try syncer.digits(kind, client)
            try await sure(text(digits))
            guard try syncer.digits(kind, client) == digits else { throw Failure.notConfirmed }
        }
        switch op {
        case .sync:
            return Self.reply(try await syncer.state(ask).value)
        case .share:
            return try await ask(.shareState, [])
        case .syncHint:
            return try await ask(.passwordHint, [])
        case .syncInvite, .shareInvite:
            return Self.reply(.text(try await syncer.invite(kind, client, ask)))
        case .syncMeet, .shareMeet:
            return Self.reply(.text(try await syncer.applicant(kind, client, ask)))
        case .syncJoin, .shareJoin:
            return Self.reply(.text(try await syncer.join(kind, try m.text(1), client, ask)))
        case .shareKeep:
            let name = try m.text(1)
            guard !name.isBlank else { throw Failure.badRequest }
            try await approve { PromptText.keep(name, $0) }
            _ = try await ask(.shareKeep, [.text(name)])
        case .syncAdmit:
            await flushSync() // the list can only be changed when nothing else waits to be sent
            try await approve(PromptText.admit)
            _ = try await ask(.syncAdmit, [.number(3)])
        case .syncConfirm:
            try await approve(PromptText.join)
            _ = try await ask(.syncConfirm, [])
        case .syncKeyNew:
            return try await ask(.spareNew, [])
        case .syncKeyMake:
            _ = try await ask(.spareMake, [try m.value(1), try m.value(2)])
        case .syncKeyShow:
            try await sure(PromptText.showSecretKey)
            return try await ask(.spareShow, [])
        case .syncKeyEnter:
            try await sure(PromptText.enter)
            try await syncer.enter(try m.text(1), password: try m.text(2), manages: true, client, ask)
        default:
            throw Failure.badRequest
        }
        syncer.part(client)
        hurrySync()
        return Self.reply()
    }

    /// Asks before the vault stays open longer or opens more easily than the owner had chosen.
    private func set(_ new: Rules, _ client: UUID) async throws -> Data {
        let (old, before) = (rules, locks)
        if old.isLooser(in: new) {
            _ = try await present(client, PromptText.rules(old, new))
            guard clients[client] != nil, rules == old, before == locks else { throw Failure.notConfirmed }
        }
        if new.asks != old.asks { try trust?.save(!new.asks) }
        rules = new
        if !new.touch { endEnrolment() }
        return Self.reply()
    }

    private nonisolated static func unixTime(_ now: Date) -> UInt64 { UInt64(max(0, now.timeIntervalSince1970)) }

    private nonisolated static func reply(_ values: Value...) -> Data { reply(values) }
    private nonisolated static func reply(_ values: [Value]) -> Data {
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
        await changing?.value // or the vault would look open, and nothing would tell which password counts
        await closing?.value
        // Looking afresh would close the vault under whoever is just opening it.
        while let last = entering {
            await last.value
            if entering == last { entering = nil }
        }
        let works = touchWorks
        // Opening afresh would also end Touch ID, so a vault that can use it is left alone.
        if open == nil && (handle == nil || again && enrolment == nil && phoneHalf == nil) { try await reopen() } else {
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

    private func reopen() async throws {
        if let reopening { return try await reopening.value } // asked for twice at once
        let mine = Task { try await openFolder() }
        reopening = mine
        defer { reopening = nil }
        try await mine.value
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
        (handle, situation) = (new, found)
    }

    private func unlock(_ m: Message, _ client: UUID) async throws -> Data {
        try m.expect(2)
        switch try m.number(0) {
        case 1:
            return try await openEnrolling(client) { try $0.call(.unlockEnrolling, try m.with(only: 1..<2)) }
        case 2:
            let (reply, _) = try await enter(client, byPassword: false) { try $0.call(.unlock, m) }
            endEnrolment()
            return reply
        case 3: // the password of a vault that was just made: nobody has shown yet that it can be typed again
            let (reply, _) = try await enter(client, byPassword: false) { try $0.call(.unlock, try m.with([0: .number(1)])) }
            endEnrolment()
            return reply
        default:
            throw Failure.badRequest
        }
    }

    /// Opens it, and lets Touch ID and the phone open it from now on. Only the password or the owner's passkey does this.
    private func openEnrolling(_ client: UUID, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        let (reply, before) = try await enter(client, work)
        let r = try Message(reply)
        var secret = try r.data(2)
        defer { secret.resetBytes(in: 0..<secret.count) }
        // Without Touch ID the password goes on working, so this is no failure.
        if before == locks {
            if rules.touch { enrolment = try? Enrolment(secret, touch, now: clock()) }
            phoneHalf = phone?.phone.flatMap { try? PhoneHalf(secret, $0, now: clock()) }
        }
        return Self.reply(.number(try r.number(0)), .number(try r.number(1)))
    }

    /// Which passkey to ask for, and for what. Nil if none opens this vault.
    private func ownPasskey() async throws -> Value? {
        guard let own, let box = own.store.load() else { return nil }
        do {
            let r = try Message(try await vault(.ownPasskeyWanted, .of(.bytes(box))))
            return .list([try r.value(0), try r.value(1)])
        } catch Failure.notFound {
            // For another vault, or for this one before its keys were replaced. It will never open anything again.
            if own.store.load() == box { try? own.store.remove() }
            return nil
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

    /// Waits for whoever is opening the vault. The next one waits until the turn is finished.
    private func enteringTurn() async -> AsyncStream<Never>.Continuation {
        let ahead = entering
        let (done, finish) = AsyncStream<Never>.makeStream()
        entering = Task { for await _ in done {} }
        await ahead?.value
        return finish
    }

    /// Opens the vault, unless something asked to lock while it was being opened.
    private func enter(_ client: UUID, afresh: Bool = true, byPassword: Bool = true, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> (reply: Data, before: Int) {
        // One at a time: the vault would silently end the session of whoever came just before.
        let asked = locks
        let turn = await enteringTurn()
        defer { turn.finish() }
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
            if [.rollbackRejected, .integrityFailure, .anchorMissing, .unsupportedFormat, .trialFormat, .resourceLimit].contains(f) { endEnrolment() }
            throw f
        }
        let r = try Message(reply)
        guard before == locks, clients[client] != nil, canWatch else {
            lock() // also after a lock: that one may have reached the vault before it opened
            await closing?.value
            throw Failure.sessionExpired
        }
        (open, examined, news) = (Open(session: try r.number(0), byPassword: byPassword, since: clock()), false, nil)
        (lastPresence, lastCheck) = (clock(), clock())
        for c in clients.values where c.program == .app && c.id != client { c.opened() }
        emptyOldTrash()
        return (reply, before)
    }

    /// What was put there so long ago that nobody will want it back. If it cannot be done now, the next time will do.
    private func emptyOldTrash() {
        guard let open else { return }
        // A Mac that has lost the time begins in 1970, and then nothing is that old.
        let (before, tooEarly) = Self.unixTime(time()).subtractingReportingOverflow(UInt64(Shelf.daysInTrash) * 86400)
        guard !tooEarly else { return }
        Task {
            guard let reply = try? await opened(.of(.number(open.session), .number(before)), { try $0.call(.emptyTrash, .of(.number(open.session), .number(before))) }),
                  let n = try? Message(reply).number(0), n > 0 else { return }
            tellWindows()
            hurrySync()
        }
    }

    private func endEnrolment() {
        guard enrolment != nil || phoneHalf != nil else { return }
        (enrolment, phoneHalf) = (nil, nil) // the vault keeps one half for both
        if let handle { queue.async { [engine] in _ = try? engine.call(handle, .forgetDevice, .of()) } }
    }

    // MARK: Filling in pages

    private static let toldToBrowsers: [Failure] = [
        .badRequest, .notAllowed, .badPage, .notFound, .chooseOne, .revisionConflict, .sessionExpired, .notConfirmed, .promptOpen, .tooManyCancels,
        .alreadyExists, .passkeyNotPossible,
    ]

    private func fill(_ op: FillOp, _ m: Message, _ client: any Listening) async throws -> Data {
        switch op {
        case .find, .fill:
            break
        case .findPasskeys, .signIn, .createPasskey:
            guard client.program == .autofill else { throw Failure.notAllowed }
            return try await passkey(op, m, client.id)
        case .save:
            guard [.chromeHost, .safari].contains(client.program) else { throw Failure.notAllowed }
            return try await save(try Saving(m), client)
        case .made:
            guard [.chromeHost, .safari].contains(client.program) else { throw Failure.notAllowed }
            let s = try Saving(m), page = try s.filling.origin()
            guard let open else { throw Failure.openGluon }
            _ = try await opened(.of(.number(open.session))) { try $0.call(.keepMade, .of(.number(open.session), .text(page.origin), .text(s.password))) }
            return Self.reply()
        case .search:
            guard client.program == .chromeHost else { throw Failure.notAllowed }
            return try await search(m, client)
        }
        let f = try Filling(m, op, from: client.program), page = try f.origin()
        if op == .fill { return try await fill(f, page, client) }
        guard let open else { return notOpen }
        // Every page may ask for a card, and none has to know whether there is one.
        if f.wanted.isOfNoSite { return Self.reply(.number(Ready.yes.rawValue), .list([])) }
        let found = try await candidates(f, open.session)
        // The extensions in Chrome and Safari run beside every page, so they learn only that there is something. The
        // other one shows the names in macOS's own window, which the owner opened and no page can read.
        let shown = client.program == .autofill ? found.map {
            Value.list([.bytes($0.id), .text(PromptText.clean($0.title)), .text(PromptText.clean($0.username))])
        } : []
        return Self.reply(.number((found.isEmpty ? Ready.nothing : .yes).rawValue), .list(shown))
    }

    /// Waits for what the owner chooses. Then it is filled in like anything else: the vault compares it with the page, and
    /// the owner is asked. The browser hears nothing of a search that ends without it.
    private func search(_ m: Message, _ client: any Listening) async throws -> Data {
        try m.expect(3)
        var place: (filling: Filling, page: Page)?
        if try m.number(0) == 0 {
            guard try m.number(1) == 1, try m.text(2).isEmpty else { throw BadMessage() }
        } else {
            let f = try Filling(m, .find, from: client.program)
            place = (f, try f.origin())
        }
        guard clients[client.id] != nil else { throw Failure.sessionExpired }
        endSearch()
        let chosen = await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            search = Search(client: client.id, place: place, chosen: c)
            openSearch()
        }
        guard let chosen, let place else { return Self.reply() }
        return try await fill(place.filling.naming(chosen), place.page, client)
    }
    private func endSearch(_ chosen: Data? = nil) {
        let s = search
        search = nil
        s?.chosen.resume(returning: chosen)
    }

    private var notOpen: Data { Self.reply(.number((touchReady ? Ready.locked : .openGluon).rawValue), .list([])) }

    /// The session, opened by Touch ID if it has to be, and until when that yes counts.
    private func session(for client: UUID, _ text: String) async throws -> (UInt64, until: ContinuousClock.Instant?) {
        var opened: (reply: Data, until: ContinuousClock.Instant)?
        if open == nil {
            do { opened = try await openByTouch(client, text, afresh: false) } catch Failure.passwordNeeded { throw Failure.openGluon }
        }
        guard let session = try opened.map({ try Message($0.reply).number(0) }) ?? open?.session else { throw Failure.sessionExpired }
        return (session, opened?.until)
    }

    private func fill(_ f: Filling, _ page: Page, _ client: any Listening) async throws -> Data {
        let (session, until) = try await session(for: client.id, PromptText.unlock(for: f, page, from: client.program))
        let found = try await candidates(f, session)
        let one = try await pick(found, f, page, client, session)
        // The vault compares the item, its revision and the page once more in the call that releases it.
        let release: @Sendable (Direct) throws -> Data = { [time] in try $0.call(.fill, f.request(session, one, at: Self.unixTime(time()))) }
        // The owner has just said yes to this page, and there was nothing else to know but the item's name.
        if let until, found.count == 1, page.addressKnown, one.saved == page.origin {
            guard clients[client.id] != nil else { throw Failure.sessionExpired }
            return try await self.opened(.of(.number(session))) { [clock] direct in
                guard clock() < until else { throw Failure.notConfirmed }
                return try release(direct)
            }
        }
        let item = Message.of(.number(session), .bytes(one.id), .bytes(one.revision))
        return try await approved(FillOp.fill.rawValue, item, item: 1, base: 2, client.id, { _ in PromptText.fill(one, f, page, from: client.program) }, release)
    }

    /// Always asked with the name of the item, also right after opening. The browser hears neither whether there
    /// was one, nor that it already had this password: only the owner is told what there is.
    private func save(_ s: Saving, _ client: any Listening) async throws -> Data {
        let page = try s.filling.origin()
        let (session, _) = try await session(for: client.id, PromptText.unlock(toSaveFor: page, in: client.program))
        // Also where nothing is filled in from, or there would be a second one.
        let meant = s.meant(try await candidates(s.filling, session, all: true))
        // Also if the answer is withheld in the end: the window must show what was saved.
        defer { for c in clients.values where c.program == .app { c.changed() } }
        guard !meant.isEmpty else {
            let new = s.add(session, at: page)
            _ = try await approved(FillOp.save.rawValue, .of(.number(session)), client.id, PromptText.save(s, page, in: client.program)) { try $0.call(.add, new) }
            return Self.reply()
        }
        let one = meant.count == 1 ? meant[0] : try await choose(meant, PromptText.chooseToReplace(page, in: client.program), page, client, session)
        let item = Message.of(.number(session), .bytes(one.id), .bytes(one.revision))
        _ = try await approved(FillOp.save.rawValue, item, item: 1, base: 2, client.id, { PromptText.replace($0, one, page, in: client.program) }) {
            // Saving the same one again would end its rules for nothing.
            let old = try Message(try $0.call(.reveal, .of(.number(session), .bytes(one.id), .number(1), .number(0))))
            if try old.text(0) == s.password { return Data() }
            return try $0.call(.edit, s.replace(session, one))
        }
        return Self.reply()
    }

    private func candidates(_ f: Filling, _ session: UInt64, all: Bool = false) async throws -> [Candidate] {
        let found = try Candidate.read(try await opened(.of(.number(session))) { try $0.call(.match, f.request(session)) })
        if all || found.isEmpty { return found }
        let quiet = try await quietItems(session)
        return found.filter { !quiet.contains($0.id) }
    }
    private func quietItems(_ session: UInt64) async throws -> Set<Data> {
        let quiet = rules.quiet
        if quiet.isEmpty { return [] }
        let ids = try await opened(.of(.number(session))) { Self.reply(.list(try $0.quietItems(session, quiet).map(Value.bytes))) }
        return Set(try Self.ids(try Message(ids).list(0)))
    }
    private static func ids(_ m: Message) throws -> [Data] { try (0..<m.count).map(m.data) }

    /// The choice is only a hint. What follows names the item, and the vault compares it with the page.
    private func pick(_ found: [Candidate], _ f: Filling, _ page: Page, _ client: any Listening, _ session: UInt64) async throws -> Candidate {
        guard !found.isEmpty else { throw Failure.notFound }
        if let item = f.item {
            guard let one = found.first(where: { $0.id == item }) else { throw Failure.notFound }
            return one
        }
        if found.count == 1 { return found[0] }
        guard client.program != .autofill else { throw Failure.chooseOne }
        return try await choose(found, PromptText.choose(f, page, from: client.program), page, client, session)
    }
    private func choose(_ found: [Candidate], _ text: String, _ page: Page, _ client: any Listening, _ session: UInt64) async throws -> Candidate {
        do {
            let names = found.map { PromptText.choice($0, page) }
            let (at, _) = try await ask(client.id) { try await $0.choose(text, from: names) }
            guard found.indices.contains(at) else { throw Failure.notConfirmed }
            return found[at]
        } catch {
            if open?.session != session { throw Failure.sessionExpired }
            throw error as? Failure ?? .notConfirmed
        }
    }

    // MARK: Passkeys

    private func passkey(_ op: FillOp, _ m: Message, _ client: UUID) async throws -> Data {
        switch op {
        case .findPasskeys:
            let l = try PasskeyLogin(m, op)
            try l.check()
            guard let open else { return notOpen }
            let found = try await passkeys(l, open.session)
            return Self.reply(.number((found.isEmpty ? Ready.nothing : .yes).rawValue), .list(found.map {
                .list([.bytes($0.id), .bytes($0.credential), .text(PromptText.clean($0.title)), .text(PromptText.clean($0.user))])
            }))
        case .signIn:
            let l = try PasskeyLogin(m, op)
            try l.check()
            let (session, _) = try await session(for: client, PromptText.unlock(for: l))
            let found = try await passkeys(l, session)
            let fitting = l.chosen.map { c in found.filter { $0.id == c.item && $0.credential == c.credential } } ?? found
            guard let one = fitting.first else { throw Failure.notFound }
            guard fitting.count == 1 else { throw Failure.chooseOne }
            let item = Message.of(.number(session), .bytes(one.id), .bytes(one.revision))
            // Always asked, also right after opening: signing in is all that a site wants, and that question
            // did not say as whom. The vault compares site, item, revision and passkey once more.
            let r = try Message(try await approved(op.rawValue, item, item: 1, base: 2, client, { _ in PromptText.signIn(one, l) }) {
                try $0.call(.passkeySign, l.sign(session, one))
            })
            return Self.reply(try r.value(0), .bytes(one.credential), try r.value(1), try r.value(2))
        case .createPasskey:
            let n = try PasskeyRegistration(m)
            try n.check()
            // Inside Gluon it could not be used when it is needed. macOS offers Gluon for it like every other app for passkeys.
            guard n.site.lowercased() != own?.domain else { throw Failure.passkeyNotPossible }
            let (session, _) = try await session(for: client, PromptText.unlock(for: n))
            // One time for both: a passkey must not grow too old while the owner reads the question.
            let now = seconds
            let plan = try PasskeyPlan.read(try await opened(.of(.number(session))) { try $0.call(.passkeyPlan, n.plan(session, now)) })
            let text = PromptText.create(n, plan)
            let work: @Sendable (Direct) throws -> Data = {
                // Told to the site only after a yes. Without one it looks like every other no.
                if case .excluded = plan { throw Failure.alreadyExists }
                return try $0.call(.passkeyCreate, n.create(session, now, plan))
            }
            // Also if the answer is withheld in the end: the window must show what was saved.
            defer { if plan == .new { for c in clients.values where c.program == .app { c.changed() } } }
            guard let c = plan.item else { return try await approved(op.rawValue, .of(.number(session)), client, text, work) }
            return try await approved(op.rawValue, .of(.number(session), .bytes(c.id), .bytes(c.revision)), item: 1, base: 2, client, { _ in text }, work)
        case .find, .fill, .save, .search, .made:
            throw Failure.badRequest // answered elsewhere
        }
    }

    private func passkeys(_ l: PasskeyLogin, _ session: UInt64) async throws -> [PasskeyFound] {
        let found = try PasskeyFound.read(try await opened(.of(.number(session))) { try $0.call(.passkeyMatch, l.match(session)) })
        let quiet = found.isEmpty ? [] : try await quietItems(session)
        return found.filter { !quiet.contains($0.id) }
    }

    // MARK: Signing for git

    /// Answers one message to the SSH agent, both without their length. The vault decides by the rules in it.
    /// Nobody is asked, a locked vault is refused at once, and no use counts as the owner being there. `wanted`
    /// says whether anybody still waits for the answer, when it is this message's turn.
    package func ssh(_ message: Data, from caller: CallerChain, wanted: @escaping @Sendable () -> Bool = { true }) async -> Data {
        let refused = Data([5])
        guard let open else {
            note(.locked, caller)
            return refused
        }
        signing += 1
        defer { signing -= 1 }
        do {
            guard signing <= Self.signingMax else { throw Failure.busy }
            let request = Message.of(.number(open.session), .number(seconds), .bytes(message))
            let reply = try await opened(request) {
                guard wanted() else { throw Failure.notConfirmed }
                return try $0.call(.sshAnswer, request)
            }
            var r = try Parts(try reply.withUnsafeBytes { try Value(reading: $0) }, 3)
            let (answer, result, by) = (try r.bytes(), try r.number(), try By(r.texts()))
            if let result = Use.Result(rawValue: result) { note(result, caller, by) } // not for the list of keys
            return answer
        } catch {
            note(error as? Failure == .sessionExpired ? .locked : .failed, caller)
            return refused
        }
    }

    /// Only ever goes forward, whatever happens to the Mac's clock. Uses of rules are counted by it.
    private var seconds: UInt64 { UInt64(max(0, (clock() - started).components.seconds)) }

    /// What was used: a rule of an item, or one of its fields.
    private struct By {
        var rule: String?, about: String?
        init(about: String? = nil) { self.about = about }
        /// From the vault: the rule's name and the item's title, or nothing.
        init(_ names: [String]) { (rule, about) = (names.first, names.count > 1 ? PromptText.item(names[1]) : nil) }
    }
    private func note(_ result: Use.Result, _ caller: CallerChain, _ by: By = By()) {
        // What is refused could be repeated without end, to push out what was not.
        if uses.count >= Self.usesKept { uses.remove(at: uses.firstIndex { $0.result.refused } ?? 0) }
        uses.append(Use(time: time(), process: Int(caller.process), programs: caller.programs, rule: by.rule, about: by.about, result: result))
    }

    // MARK: Programs in the terminal

    /// One field as text, always after a question of its own. The owner can read why there was none. The
    /// caller cannot, but does see how long it took.
    private func read(_ m: Message, _ client: any Listening) async throws -> Data {
        let caller = client.caller
        var by = By()
        do {
            try m.expect(1)
            guard let session = open?.session else {
                let text = try await readLocked(try m.text(0), client) { by.about = $0 }
                note(.read, caller, by)
                return Self.reply(text)
            }
            let request = Message.of(.number(session), try m.value(0))
            let found = try Message(try await opened(request) { try $0.call(.locate, request) })
            let (id, part, index) = (try found.data(0), try found.number(2), try found.number(3))
            let item = Message.of(.number(session), .bytes(id), try found.value(1))
            let reply = try await approved(CliOp.read.rawValue, item, item: 1, base: 2, client.id, phone: true, {
                by.about = try PromptText.field($0, part, index)
                return try PromptText.read($0, part, index, for: caller)
            }) { [time] in try Self.give($0, session, id, part, index, time()) }
            guard clients[client.id] != nil else { throw Failure.notConfirmed }
            let text = try Message(reply).value(0)
            note(.read, caller, by)
            return Self.reply(text)
        } catch {
            let why: Use.Result = switch error as? Failure {
            case .sessionExpired: .locked
            case .notFound: .noSuchField
            case .notConfirmed, .promptOpen, .tooManyCancels: .notConfirmed
            default: .failed
            }
            note(why, caller, by)
            throw error
        }
    }

    private nonisolated static func give(_ direct: Direct, _ session: UInt64, _ id: Data, _ part: UInt64, _ index: UInt64, _ now: Date) throws -> Data {
        switch part {
        case 4: try direct.call(.oneTimeCode, .of(.number(session), .bytes(id), .number(unixTime(now)))) // of the moment of the yes
        case 5: reply(.text(try direct.item(session, id).username))
        default: try direct.call(.reveal, .of(.number(session), .bytes(id), .number(part), .number(index)))
        }
    }

    /// The owner is away and the vault is locked. A yes on the phone opens it for this one answer. All of it is
    /// one turn of the queue, and for everybody else the vault stays locked.
    private func readLocked(_ reference: String, _ client: any Listening, _ about: (String) -> Void) async throws -> Value {
        guard let phone, let half = phoneHalf, half.isGood(now: clock()), handle != nil, !examined else { throw Failure.sessionExpired }
        let (before, text) = (locks, try PromptText.readLocked(reference, for: client.caller))
        let prompt = PhonePrompt(phone, beside: nil, until: time() + Self.seconds(phoneLimit))
        var secret: Data
        let until: ContinuousClock.Instant
        do { (secret, until) = try await ask(client.id, by: prompt) { _ in try await prompt.open(half, text) } } catch let f as Failure { throw f } catch { throw Failure.notConfirmed }
        defer { secret.resetBytes(in: 0..<secret.count) }
        let turn = await enteringTurn()
        defer { turn.finish() }
        await closing?.value
        // If the owner is back and has opened it, this program can ask again.
        guard before == locks, open == nil, !examined, phoneHalf?.id == half.id, clients[client.id] != nil else { throw Failure.sessionExpired }
        let opening = Message.of(.bytes(secret))
        let result: Data
        do {
            result = try await vault { [clock, time] direct in
                guard clock() < until else { throw Failure.notConfirmed }
                let session: UInt64
                do { session = try Message(try direct.call(.unlockDevice, opening)).number(0) } catch { throw Refused(why: error) }
                defer { _ = try? direct.call(.lock, .of()) }
                let found = try Message(try direct.call(.locate, .of(.number(session), .text(reference))))
                let (id, part, index) = (try found.data(0), try found.number(2), try found.number(3))
                let about = try PromptText.field(try direct.item(session, id), part, index)
                return Self.reply(.text(about), try Message(try Self.give(direct, session, id, part, index, time())).value(0))
            }
        } catch let r as Refused {
            endEnrolment() // forgotten, or not to be trusted any more
            throw r.why as? Failure == .notFound ? Failure.sessionExpired : r.why
        }
        let r = try Message(result)
        about(try r.text(0))
        guard clients[client.id] != nil else { throw Failure.notConfirmed }
        return try r.value(1)
    }
    private struct Refused: Error { let why: any Error }
    private nonisolated static func seconds(_ d: Duration) -> TimeInterval { TimeInterval(d.components.seconds) }

    /// Sends a request with the secret in it, if a rule allows it. The vault alone decides, and what it hands
    /// out is sent as it is. Nobody is asked, as for git.
    private func http(_ m: Message, _ client: any Listening) async throws -> Data {
        let (caller, id) = (client.caller, UUID())
        // Before the vault counts it. Each answer may take up some memory.
        guard sending.count < Self.sendingMax else { throw Failure.busy }
        sending[id] = (client.id, nil)
        defer { sending[id] = nil }
        let parcel: Courier.Parcel, by: By, session: UInt64, request: Message
        do {
            guard let open else { throw Failure.sessionExpired }
            session = open.session
            try m.expect(5)
            let body = try m.data(4)
            request = try Message(list: [.number(session), .number(seconds)] + (0..<4).map(m.value) + [.number(UInt64(body.count))])
            var r = try Parts(try await opened(request) { try $0.call(.httpPrepare, request) }.withUnsafeBytes { try Value(reading: $0) }, 3)
            let result = try r.number()
            by = try By(r.texts())
            var allowed = try Parts(try r.next())
            guard result == 1 else {
                note(Use.Result(rawValue: result) ?? .failed, caller, by)
                throw Failure.notGiven
            }
            parcel = try Courier.Parcel(try allowed.next(), method: try m.text(1), body: body)
        } catch Failure.notGiven { throw Failure.notGiven } catch {
            note(error as? Failure == .sessionExpired ? .locked : .failed, caller)
            throw error
        }
        do {
            // From here on a lock, or the caller's end, stops it.
            guard clients[client.id] != nil else { throw CancellationError() }
            let task = Task { [courier] in await courier.send(parcel) }
            sending[id]?.task = task
            let trip = await task.value
            // macOS may send a GET more than once. The rule's limit is meant for what the server gets.
            for _ in 1..<max(1, trip.sent) { _ = try? await opened(request) { [request] in try $0.call(.httpPrepare, request) } }
            let answer = try trip.result.get()
            let check = try Message(list: [.number(session), .list(parcel.secrets.map(Value.text)), .list(answer.texts.map(Value.bytes))])
            guard try Message(try await opened(check, aside: true) { try $0.call(.httpCheck, check) }).number(0) == 0 else { throw Failure.answerWithheld }
            note(.sent, caller, by)
            return Self.reply(.number(UInt64(answer.status)), .list(answer.headers.map { .list([.text($0.name), .text($0.value)]) }), .bytes(answer.body))
        } catch {
            let withheld = error as? Failure == .answerWithheld
            note(withheld ? .withheld : .noAnswer, caller, by)
            throw withheld ? Failure.answerWithheld : .noAnswer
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
        keeper?.startAfresh()
        (situation, examined, news) = (.ready, false, clients[client] == nil ? (op, .success(true)) : nil)
        return reply
    }

    /// Goes on during a lock, so its result is told whatever happened meanwhile.
    private func changeKeys(_ op: Op, _ m: Message, _ client: UUID) async throws -> Data {
        guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
        let (over, finish) = AsyncStream<Never>.makeStream(), before = changing
        changing = Task {
            await before?.value
            for await _ in over {}
        }
        defer { finish.finish() }
        let result: Result<Data, any Error>
        do {
            result = .success(try await vault(op, m))
            endEnrolment()
            if op == .rotate { keeper?.startAfresh(sameVault: true) }
        } catch {
            result = .failure(error)
            if op == .rotate, error as? Failure == .indeterminate { keeper?.mayHaveOld() }
        }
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

    private func vault(aside: Bool = false, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        _ = await reopening?.result
        guard let handle else { throw Failure.busy }
        let direct = Direct(engine: engine, handle: handle)
        if aside { return try await background { try work(direct) } }
        return try await onQueue { try work(direct) }
    }
    private func vault(_ op: Op, _ m: Message) async throws -> Data { try await vault { try $0.call(op, m) } }

    /// For what belongs to one unlock, which every such request names first. `aside` holds up nothing else.
    private func opened(_ m: Message, aside: Bool = false, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        guard let open, try m.number(0) == open.session else { throw Failure.sessionExpired }
        do {
            let reply = try await vault(aside: aside, work)
            guard self.open?.session == open.session else { throw Failure.sessionExpired }
            return reply
        } catch Failure.sessionExpired {
            if self.open?.session == open.session { lock() } // the vault closed by itself
            throw Failure.sessionExpired
        }
    }

    // MARK: Asking the owner

    private func ask<T>(_ client: UUID, by phone: PhonePrompt? = nil, _ show: @MainActor (any Prompt) async throws -> T) async throws -> (T, until: ContinuousClock.Instant) {
        // It may have left before there was a question to withdraw.
        guard let program = clients[client]?.program else { throw Failure.sessionExpired }
        return try await gate.ask(client, program, by: phone.map { ($0, phoneLimit) }, show)
    }

    /// `phone`: also there, if the owner has added one.
    private func present(_ client: UUID, _ text: String, phone also: Bool = false) async throws -> (Void, until: ContinuousClock.Instant) {
        let both = also && phone?.phone != nil ? PhonePrompt(phone!, beside: touch.prompt(), until: time() + Self.seconds(phoneLimit)) : nil
        do { return try await ask(client, by: both) { try await $0.confirm(text) } } catch let f as Failure { throw f } catch { throw Failure.notConfirmed }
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
        _ op: UInt32, _ m: Message, item at: Int? = nil, base: Int? = nil, _ client: UUID, phone: Bool = false,
        _ text: (Item) throws -> String, _ work: @escaping @Sendable (Direct) throws -> Data
    ) async throws -> Data {
        try await approved(op, m, item: at, base: base, client, phone, asking: { try text(try $0.orThrow()) }, work)
    }
    /// What Gluon's own window shows or copies. The owner may have said yes to all of it, for as long as the
    /// vault is open. Nobody else comes here.
    private func shown(_ op: UInt32, _ m: Message, _ client: UUID, _ text: (Item) throws -> String, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        rules.asks ? try await approved(op, m, item: 1, client, text, work) : try await opened(m, work)
    }
    private func approved(_ op: UInt32, _ m: Message, _ client: UUID, _ text: String, _ work: @escaping @Sendable (Direct) throws -> Data) async throws -> Data {
        try await approved(op, m, item: nil, base: nil, client, false, asking: { _ in text }, work)
    }

    private func approved(
        _ op: UInt32, _ m: Message, item at: Int?, base: Int?, _ client: UUID, _ phone: Bool,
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
            until = try await present(client, try text(item), phone: phone).until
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
        let reply = try await shown(AgentOp.copy.rawValue, m, client, { try PromptText.copy($0, part, index) }) { [time] direct in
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
