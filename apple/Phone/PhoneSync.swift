import Foundation
import GluonCore
import GluonPhoneLink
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
    var isOn: Bool { state.map { $0.situation != .off } ?? false }

    /// The items may be others now.
    @ObservationIgnored var arrived: @MainActor () async -> Void = {}
    @ObservationIgnored weak var answering: (any Answering)?
    @ObservationIgnored private let syncer: Syncer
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
    /// Part of what is signed, as on the Mac.
    static func built() -> PhoneSync? {
        func server(_ name: String) -> URL? { (Bundle.main.object(forInfoDictionaryKey: name) as? String).flatMap(Pair.relay) }
        guard let sync = server("gluonSync"), let relay = server("gluonRelay") else { return nil }
        return PhoneSync(Syncer(SyncServer(sync), RelayMailbox(relay)))
    }

    func begin(_ vault: PhoneVault, _ session: UInt64) {
        stop()
        let code = held
        held = nil
        open = (vault, session)
        syncer.begin(session)
        tend()
        Task {
            await refresh()
            if let code { await join(code) }
        }
    }
    /// At a lock.
    func stop() {
        turn += 1
        let code = held
        cancel()
        held = code
        syncer.stop()
        (open, state) = (nil, nil)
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
        if let new = try? await syncer.state(ask(open)), mine == turn, new != state { state = new }
    }

    // MARK: Joining the Mac

    /// Whatever was read by the camera, while the owner has still to choose a password.
    func hold(_ code: String) {
        cancel()
        if SyncCode.read(code) == nil { problem = said(Failure.badSyncCode) } else { held = code }
    }
    /// Whatever was read by the camera.
    func join(_ code: String) async {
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
    }
    /// The items stay. The other devices are not told.
    func leave() async {
        await act { try await $0(.syncLeave, []) }
    }

    #if targetEnvironment(simulator)
    /// To look at the screens.
    func show(_ s: SyncState? = nil, digits d: String? = nil) {
        if let s { state = s }
        digits = d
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
