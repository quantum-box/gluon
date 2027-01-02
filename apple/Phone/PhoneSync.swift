import Foundation
import GluonCore
import Observation

/// What the same QR code can bring along: this phone may answer the Mac's questions too.
@MainActor protocol Answering: AnyObject {
    /// Tells the Mac about this phone. Nothing is kept yet, and it is no trouble if that fails.
    func offer(_ code: String) async
    /// The owner has compared the digits.
    func takeUp() async
    func withdraw()
}

/// Keeps the vault on this phone in step with the owner's other devices, while the app is on the screen. A trial.
/// The exchange is the one of the Mac's agent. Here are only the owner's steps.
@MainActor @Observable final class PhoneSync {
    private(set) var state: SyncState?
    /// To be compared with those on the Mac.
    private(set) var digits: String?
    /// Reading a code, or waiting for the Mac to answer it.
    private(set) var working = false
    private(set) var problem: String?
    /// Read before there was an empty vault here. Used as soon as there is.
    private(set) var held: String?
    /// The Secret Key, scanned or typed. With the password it needs no other device.
    private(set) var key: String?
    /// What the Mac told of its password with that code.
    var hint: Data? { held.flatMap(SyncCode.hint) }
    /// Whom the owner shares with, and what. Nil until this phone is one of their devices.
    private(set) var sharing: Sharing?
    /// For the other person to read, until they have.
    private(set) var personCode: String?
    /// To be compared with those that the other person sees.
    private(set) var personDigits: String?
    var isOn: Bool { state.map { $0.situation != .off } ?? false }

    /// The items may be others now.
    @ObservationIgnored var arrived: @MainActor () async -> Void = {}
    /// Asks for a face or a finger. What gives something to others is only for the owner.
    @ObservationIgnored var prove: @MainActor (String) async throws -> Void = { _ in throw Latch.Shut.over }
    @ObservationIgnored weak var answering: (any Answering)?
    @ObservationIgnored private let syncer: Syncer
    /// To go on with as soon as there is an empty vault.
    @ObservationIgnored private var password: String?
    @ObservationIgnored private var open: (vault: PhoneVault, session: UInt64)?
    /// Counts openings and ends.
    @ObservationIgnored private var turn = 0
    /// Counts the codes that were read, and given up.
    @ObservationIgnored private var attempt = 0
    /// There is only one screen here that adds this phone.
    @ObservationIgnored private let me = UUID()

    init(_ syncer: Syncer) {
        self.syncer = syncer
        syncer.changed = { [weak self] in
            Task {
                await self?.refresh()
                await self?.arrived()
            }
        }
    }
    static func built() -> PhoneSync? { Syncer.built().map(PhoneSync.init) }

    func begin(_ vault: PhoneVault, _ session: UInt64) {
        stop()
        let code = held, typed = password
        (held, password) = (nil, nil)
        open = (vault, session)
        syncer.begin(session)
        tend()
        Task {
            await refresh()
            if let typed { await enter(typed) } else if let code { await join(code) }
        }
    }
    /// At a lock.
    func stop() {
        turn += 1
        let kept = (held, key, password)
        cancel()
        (held, key, password) = kept
        syncer.stop()
        (open, state, sharing) = (nil, nil, nil)
    }
    /// Often, while the vault is open.
    func tend() {
        if let open { syncer.tend(open.session, now: .now, ask(open)) }
    }
    /// Without waiting for the next time.
    func hurry() { syncer.hurry() }
    func refresh() async {
        guard let open else { return }
        let mine = turn
        guard let new = try? await syncer.state(ask(open)), mine == turn else { return }
        if new != state { state = new }
        let people = new.situation == .on ? try? await known(ask(open)) : nil
        if mine == turn, people != sharing { sharing = people }
    }

    // MARK: Joining the Mac

    /// Whatever was read by the camera, while the owner has still to choose a password.
    func hold(_ code: String) {
        cancel()
        if Self.isKey(code) { key = code } else if SyncCode.read(code) == nil { problem = said(Failure.badSyncCode) } else { held = code }
    }
    static func isKey(_ code: String) -> Bool { code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("gsk0") }
    /// The vault that opens next is an empty one with this password, and is to come in with the key.
    func prepare(_ code: String, password: String) {
        hold(code)
        if key != nil { self.password = password }
    }
    /// It did not come so far.
    func forgetPassword() { password = nil }
    private func enter(_ password: String) async {
        guard let open, let key, !working else { return }
        let mine = attempt
        (working, problem) = (true, nil)
        do {
            try await syncer.enter(key, password: password, manages: false, me, ask(open))
            guard mine == attempt else { return }
            cancel()
            syncer.hurry()
            tend()
        } catch { if mine == attempt { (problem, working) = (said(error), false) } }
        await refresh()
    }
    /// Whatever was read by the camera.
    func join(_ code: String) async {
        if Self.isKey(code) { return hold(code) }
        guard let open, !working else { return }
        cancel()
        let mine = attempt
        working = true
        // First, so that the Mac knows of it when it shows the digits.
        await answering?.offer(code)
        guard mine == attempt else { return }
        do {
            let new = try await syncer.join(.device, code, me, ask(open))
            if mine == attempt { (digits, working) = (new, false) }
        } catch { if mine == attempt { (problem, working) = (said(error), false) } }
    }
    /// The owner has compared the digits.
    func confirm() async {
        guard digits != nil else { return }
        await act { [answering] ask in
            let r = try await ask(.syncConfirm, [])
            await answering?.takeUp()
            return r
        }
    }
    func cancel() {
        attempt += 1
        syncer.part(me)
        answering?.withdraw()
        (digits, working, problem, held) = (nil, false, nil, nil)
        (key, password) = (nil, nil)
        (personCode, personDigits) = (nil, nil)
    }
    /// The items stay. The other devices are not told.
    func leave() async {
        await act { try await $0(.syncLeave, []) }
    }

    // MARK: Other people

    /// Shows a code, and waits until someone has read it.
    func invitePerson() async {
        await meet { [syncer, me] ask, show in
            show(try await syncer.invite(.person, me, ask))
            return try await syncer.applicant(.person, me, ask)
        }
    }
    /// Whatever was read by the camera, or pasted.
    func meetPerson(_ code: String) async {
        await meet { [syncer, me] ask, _ in try await syncer.join(.person, code, me, ask) }
    }
    private func meet(_ find: @MainActor (Syncer.Ask, @MainActor (String) -> Void) async throws -> String) async {
        guard let open, !working else { return }
        cancel()
        let mine = attempt
        working = true
        do {
            let new = try await find(ask(open)) { if mine == attempt { personCode = $0 } }
            if mine == attempt { (personDigits, personCode, working) = (new, nil, false) }
        } catch { if mine == attempt { (problem, personCode, working) = (saidOfPeople(error), nil, false) } }
    }
    /// The owner has compared the digits, and calls them this. Nothing is shared by that.
    func keepPerson(_ name: String) async -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let digits = personDigits, !name.isEmpty else { return false }
        let done = await change(String(localized: "Add “\(name)” to the people you share with")) { [syncer, me] ask in
            guard try syncer.digits(.person, me) == digits else { throw Failure.notConfirmed }
            _ = try await ask(.shareKeep, [.text(name)])
        }
        if done { cancel() }
        return done
    }
    func forget(_ p: Sharing.Person) async { await change(nil) { _ = try await $0(.shareForget, [.bytes(p.id)]) } }

    func share(_ item: Item, with p: Sharing.Person, _ role: Sharing.Role, programs: Bool) async -> Bool {
        await change(String(localized: "Share “\(item.name)” with “\(p.name.visible)”")) {
            _ = try await $0(.shareItem, [.bytes(item.id), .bytes(p.id), .number(Sharing.number(role, programs: programs))])
        }
    }
    /// Must be easy, so nobody is asked.
    func takeBack(_ s: Sharing.Share) async {
        await change(nil) { _ = try await $0(.shareItem, [.bytes(s.item), .bytes(s.person), .number(Sharing.number(.none, programs: false))]) }
    }
    /// With all that is in it, also what comes into it later.
    func share(_ space: Space, with p: Sharing.Person, _ role: Sharing.Role, programs: Bool) async -> Bool {
        await change(String(localized: "Share “\(space.name)” with “\(p.name.visible)”")) {
            _ = try await $0(.shareVault, [.text(space.id), .bytes(p.id), .number(Sharing.number(role, programs: programs))])
        }
    }
    func takeBack(_ w: Sharing.Whole) async {
        await change(nil) { _ = try await $0(.shareVault, [.text(w.space), .bytes(w.person), .number(Sharing.number(.none, programs: false))]) }
    }
    /// Gives up what was changed here.
    func follow(_ item: Item) async {
        if await change(String(localized: "Replace “\(item.name)” with their version"), { _ = try await $0(.shareFollow, [.bytes(item.id)]) }) { await arrived() }
    }

    @discardableResult private func change(_ reason: String?, _ what: @MainActor (Syncer.Ask) async throws -> Void) async -> Bool {
        guard let open, !working else { return false }
        let mine = attempt
        (working, problem) = (true, nil)
        do {
            if let reason { try await prove(reason) }
            guard mine == attempt else { return false } // locked, or left
            try await what(ask(open))
            guard mine == attempt else { return false }
            working = false
        } catch {
            guard mine == attempt else { return false }
            working = false
            if case Latch.Shut.cancelled = error { return false }
            problem = saidOfPeople(error)
            return false
        }
        syncer.hurry()
        tend()
        await refresh()
        return true
    }
    private func known(_ ask: Syncer.Ask) async throws -> Sharing {
        var p = try Parts(try await ask(.shareState, []).withUnsafeBytes { try Value(reading: $0) }, 4)
        var spaces = try Parts(try await ask(.shareVaults, []).withUnsafeBytes { try Value(reading: $0) }, 2)
        return try Sharing(&p, spaces: &spaces)
    }
    /// A problem that was read.
    func calm() { problem = nil }

    #if targetEnvironment(simulator)
    /// To look at the screens.
    func show(_ s: SyncState? = nil, digits d: String? = nil, _ people: Sharing? = nil, personCode c: String? = nil, personDigits p: String? = nil) {
        if let s { state = s }
        if let people { sharing = people }
        (digits, personCode, personDigits) = (d, c, p)
    }
    #endif

    private func act(_ what: (Syncer.Ask) async throws -> Data) async {
        guard let open, !working else { return }
        let mine = turn
        working = true
        do {
            _ = try await what(ask(open))
            guard mine == turn else { return }
            cancel()
            syncer.stop() // it looks afresh
            tend()
        } catch {
            guard mine == turn else { return }
            (problem, working) = (said(error), false)
        }
        await refresh()
    }
    private func ask(_ o: (vault: PhoneVault, session: UInt64)) -> Syncer.Ask {
        { op, values in try await o.vault.pass(o.session, op, values) }
    }
}
