import Foundation
import Observation

/// What became of the last thing the owner asked for. Shown under the buttons that asked.
public enum Outcome: Equatable, Sendable {
    case none
    /// The agent's question is on the screen, or about to be.
    case waiting
    case done(String), refused(String), failed(String)
}

/// Runs one thing at a time that the agent may ask the owner about, and tells how it ended.
@MainActor @Observable
public final class Asking {
    public private(set) var outcome = Outcome.none
    public var waiting: Bool { outcome == .waiting }

    private final class One {
        var task: Task<Void, Never>?
        var unwanted = false
        var over = false
    }
    @ObservationIgnored private var last: One?
    @ObservationIgnored private let takeBack: @MainActor () async -> Void

    init(takeBack: @escaping @MainActor () async -> Void) { self.takeBack = takeBack }

    /// `refused` is what stays true after a no. `work` returns what to say after it was done.
    public func callAsFunction(refused: String, _ work: @escaping @MainActor () async throws -> String?) async {
        guard !waiting else { return }
        let one = One(), before = last
        (last, outcome) = (one, .waiting)
        one.task = Task {
            await before?.task?.value // taken back, but not gone yet
            var end = Outcome.refused(refused)
            if !one.unwanted {
                do { end = try await work().map(Outcome.done) ?? .none } catch { end = Self.end(error, refused) }
            }
            one.over = true
            if last === one { outcome = end }
        }
        await one.task?.value
    }

    /// For what the agent does without asking anybody. Only a failure is told, after `about`. Returns whether
    /// it was done.
    @discardableResult public func quietly(about: String = "", _ work: @escaping @MainActor () async throws -> Void) async -> Bool {
        guard !waiting else { return false }
        let one = One(), before = last
        one.task = before?.task // may still be on its way out
        (last, outcome) = (one, .none)
        do {
            try await work()
            return true
        } catch {
            if last === one { outcome = Self.end(error, "", about) }
            return false
        }
    }

    /// The owner no longer wants it. Whether it was done all the same shows when it ends.
    public func stop() {
        guard waiting, let one = last, !one.unwanted else { return }
        withdraw(one)
    }

    /// Whatever was asked belongs to something that is no longer shown, so nothing is told of it.
    public func forget() {
        let one = last
        if let one, waiting { withdraw(one) }
        outcome = .none
        last = One() // no longer the one whose end counts
        last?.task = one?.task
    }

    public func say(_ text: String) { if !waiting { outcome = .done(text) } }
    public func clear(_ text: String) { if outcome == .done(text) { outcome = .none } }
    /// What was done is no longer so.
    func clearDone() { if case .done = outcome { outcome = .none } }

    private func withdraw(_ one: One) {
        one.unwanted = true
        Task {
            // Again until it has ended: the question may not have been on the screen yet.
            while !one.over {
                await takeBack()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private static func end(_ error: any Error, _ refused: String, _ about: String = "") -> Outcome {
        switch error as? Failure {
        case .notConfirmed: .refused(refused)
        case .tooManyCancels: .failed(sentences(about, L("You canceled three times in a row, so nothing is accepted for 5 minutes. Wait 5 minutes, and then press the button again")))
        case .promptOpen: .failed(sentences(about, L("Another question is open. Please answer that one first")))
        default: .failed(sentences(about, AppModel.describe(error)))
        }
    }
}
