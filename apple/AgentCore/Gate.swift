import CryptoKit
import Foundation
import GluonCore

/// The checks that need the owner at this Mac.
@MainActor package protocol Touch {
    /// Changes when a finger is added or removed. Nil without Touch ID.
    var fingers: Data? { get }
    /// A key that only these fingers can use, held by the Secure Enclave.
    func makeKey() throws -> (key: Data, lock: P256.KeyAgreement.PublicKey)
    /// Good for one question.
    func prompt() -> any Prompt
}

/// Every way to end without a yes is an error: a `PromptEnd`, or whatever the key itself says.
@MainActor package protocol Prompt: AnyObject, Sendable {
    /// Touch ID or the Mac's login password.
    func confirm(_ text: String) async throws
    /// Touch ID only. Succeeds only if the key really worked.
    func agree(_ key: Data, with partner: P256.KeyAgreement.PublicKey, _ text: String) async throws -> SharedSecret
    func cancel()
}

package enum PromptEnd: Error {
    /// The owner said no.
    case cancelled
    /// We or macOS took it away.
    case withdrawn
    case failed
}

/// Shows one question at a time, and accepts an answer only while nothing has happened in between.
@MainActor final class Gate {
    static let cancelsAllowed = 3
    static let cancelWindow = Duration.seconds(60)
    static let block = Duration.seconds(5 * 60)

    private struct Asking {
        let client: UUID
        let prompt: any Prompt
        var withdrawn = false
    }

    private let touch: any Touch
    private let limit: Duration
    private let clock: @Sendable () -> ContinuousClock.Instant
    private var asking: Asking?
    /// By kind of client: connecting again does not start a new count.
    private var cancels: [Program: [ContinuousClock.Instant]] = [:]
    private var blocked: [Program: ContinuousClock.Instant] = [:]

    init(_ touch: any Touch, limit: Duration, clock: @escaping @Sendable () -> ContinuousClock.Instant) {
        (self.touch, self.limit, self.clock) = (touch, limit, clock)
    }

    /// Returns the answer and until when it counts.
    func ask<T>(_ client: UUID, _ kind: Program, _ show: @MainActor (any Prompt) async throws -> T) async throws -> (T, until: ContinuousClock.Instant) {
        if let end = blocked[kind], clock() < end { throw Failure.tooManyCancels }
        guard asking == nil else { throw Failure.promptOpen }
        let prompt = touch.prompt()
        asking = Asking(client: client, prompt: prompt)
        let until = clock() + limit
        let timer = Task { [limit] in
            try await Task.sleep(for: limit)
            withdraw()
        }
        defer {
            timer.cancel()
            prompt.cancel() // never good for a second question
            asking = nil
        }
        do {
            let answer = try await show(prompt)
            guard asking?.withdrawn == false, clock() < until else { throw Failure.notConfirmed }
            return (answer, until)
        } catch PromptEnd.cancelled {
            if asking?.withdrawn == false { count(kind) }
            throw Failure.notConfirmed
        }
    }

    /// The question is no longer worth an answer. With a client, only if it is that client's.
    func withdraw(for client: UUID? = nil) {
        guard let now = asking, client == nil || now.client == client else { return }
        asking?.withdrawn = true
        now.prompt.cancel()
    }

    private func count(_ kind: Program) {
        let now = clock()
        let recent = cancels[kind, default: []].filter { now - $0 < Self.cancelWindow } + [now]
        cancels[kind] = recent
        if recent.count >= Self.cancelsAllowed { (blocked[kind], cancels[kind]) = (now + Self.block, []) }
    }
}
