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
        /// Never registered: say what will happen first.
        case explain
        /// Registered programs are found by their place, so it must be the final one.
        case misplaced
        case approval
        case ready
        case trouble(Failure)
        case refusedByMac(String)
    }

    public private(set) var step = Step.looking
    private let registration: any Registration
    private let signed: Bool
    private let placed: Bool
    private let greet: @Sendable () throws -> Void
    private var running = false

    public init(_ registration: any Registration, signed: Bool, placed: Bool, greet: @escaping @Sendable () throws -> Void) {
        (self.registration, self.signed, self.placed, self.greet) = (registration, signed, placed, greet)
    }

    /// Changes nothing, except that an agent left from another build is replaced by ours.
    public func look() async { await once { await self.connect(replacing: true) } }

    public static var isSigned: Bool { Identity.team != nil }

    public func register() async {
        await once {
            do { try self.registration.register() } catch {
                // Waiting for the owner is reported as an error too.
                if self.registration.status != .waiting { return self.step = .refusedByMac(error.localizedDescription) }
            }
            await self.connect(replacing: false)
            if self.step == .approval { self.registration.openSettings() }
        }
    }

    /// For the owner's button when the agent does not answer as it should.
    public func registerAgain() async { await once { await self.replace() } }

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
