import Foundation
import Observation

/// Whether macOS starts the agent for us.
public enum Registered: Sendable {
    case no, waiting, yes
}

@MainActor public protocol Registration {
    var status: Registered { get }
    func register() throws
    /// Returns only when the running agent is gone, and its keys with it.
    func unregister() async throws
    func openSettings()
}

/// Everything between starting the app and talking to the right agent.
@MainActor @Observable
public final class AgentSetup {
    public enum Step: Equatable, Sendable {
        case looking
        /// Not registered. The window does that on its own the first time.
        case explain
        /// Registered programs are found by their place, so it must be the final one.
        case misplaced
        case approval
        case ready
        case trouble(Failure)
        case refusedByMac(String)
    }

    public private(set) var step = Step.looking {
        didSet { if step == .ready { worked = true } }
    }
    /// It has answered on this Mac before. If it needs a permission now, somebody took that away.
    public private(set) var worked: Bool
    /// Trying again without saying so yet.
    public private(set) var trying = false
    private let registration: any Registration
    private let signed: Bool
    private let placed: Bool
    private let greet: @Sendable () throws -> Void
    private var running = false
    private var stopped = false

    public init(_ registration: any Registration, signed: Bool, placed: Bool, worked: Bool = false, greet: @escaping @Sendable () throws -> Void) {
        (self.registration, self.signed, self.placed, self.worked, self.greet) = (registration, signed, placed, worked, greet)
    }

    /// Changes nothing, except that an agent left from another build is replaced by ours.
    public func look() async { await once { await self.connect(replacing: true) } }

    /// An agent that has just been started, or starts again, needs a moment before it answers.
    public func reach(for limit: Duration = .seconds(5), every pause: Duration = .milliseconds(500)) async {
        guard !trying else { return }
        trying = true
        defer { trying = false }
        let end = ContinuousClock.now + limit
        while !Task.isCancelled {
            await look()
            guard step == .trouble(.unreachable), .now + pause < end else { return }
            try? await Task.sleep(for: pause)
        }
    }

    /// Goes on by itself when the owner has allowed it in the settings of the Mac.
    public func waitForApproval(every pause: Duration = .seconds(1)) async {
        while step == .approval, !Task.isCancelled {
            try? await Task.sleep(for: pause)
            await look()
        }
    }

    /// The owner's button: registers if nobody did, and shows where to allow it.
    public func allow() async {
        if step == .explain {
            await register()
            guard step == .approval else { return }
        }
        registration.openSettings()
    }

    /// The first time, on its own. One that has just been started needs a moment before it answers.
    public func begin() async {
        await register()
        if step == .trouble(.unreachable) { await reach() }
    }

    public static var isSigned: Bool { Identity.team != nil }

    /// Asks macOS to run the agent. It opens the settings only from the owner's button (see `allow`).
    public func register() async {
        await once {
            do { try self.registration.register() } catch {
                // Waiting for the owner is reported as an error too.
                if self.registration.status != .waiting { return self.step = .refusedByMac(error.localizedDescription) }
            }
            await self.connect(replacing: false)
        }
    }

    /// For the owner's button when the agent does not answer as it should.
    public func registerAgain() async { await once { await self.replace() } }

    /// Before the app itself is exchanged: returns when the agent is gone. Until `goOn` nothing starts another one,
    /// although the window notices the loss.
    public func stop() async {
        while running { try? await Task.sleep(for: .milliseconds(50)) }
        (running, stopped, worked, step) = (true, true, false, .looking)
        // If macOS refuses, the new app replaces the agent as one of another build.
        if registration.status != .no { try? await registration.unregister() }
    }
    /// The app was not exchanged after all.
    public func goOn() async {
        guard stopped else { return }
        (running, stopped) = (false, false)
        await begin()
    }

    public func openSettings() { registration.openSettings() }

    private func once(_ work: () async -> Void) async {
        guard !running else { return }
        running = true
        defer { running = false }
        await work()
    }

    private func connect(replacing: Bool) async {
        guard signed else { return step = .trouble(.unsigned) }
        guard placed else { return step = .misplaced }
        switch registration.status {
        case .no: step = .explain
        case .waiting: step = .approval
        case .yes:
            do {
                try await background(greet)
                step = .ready
            } catch Failure.outdated where replacing {
                await replace()
            } catch {
                step = .trouble(error as? Failure ?? .unreachable)
            }
        }
    }

    private func replace() async {
        // Even if macOS refuses one step, what counts is who answers in the end.
        var refusal: (any Error)?
        if registration.status != .no { do { try await registration.unregister() } catch { refusal = error } }
        do { try registration.register() } catch { refusal = refusal ?? error }
        await connect(replacing: false)
        if let refusal, ![.ready, .approval, .trouble(.impostor)].contains(step) { step = .refusedByMac(refusal.localizedDescription) }
    }
}
