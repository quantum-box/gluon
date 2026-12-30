import Foundation
import GluonCore
import Observation

/// What the sheet over another app shows. It holds the vault itself, from the face or the finger until something is
/// filled in or the sheet goes away.
@MainActor @Observable final class FillModel {
    /// What iOS asks for.
    enum Ask: Sendable {
        /// Without a page if iOS did not say where this is for.
        case fill(Wanted, PhoneVault.Page?)
        /// A site that takes a passkey mostly takes a password too, and iOS asks only once.
        case signIn(PhoneVault.SignIn, orAt: PhoneVault.Page?)
    }
    enum Choice: Hashable, Identifiable, Sendable {
        case login(PhoneVault.Login)
        case passkey(PhoneVault.Passkey)
        var id: Self { self }
    }
    enum Step: Equatable {
        case looking
        case choices([Choice])
        case stopped(String, canRetry: Bool)
    }
    enum Filled: Sendable {
        case password(user: String, password: String)
        case code(String)
        case signedIn(PhoneVault.SignIn, credential: Data, PhoneVault.Signed)
    }

    private(set) var step = Step.looking
    private let home: Home?
    private let vault: PhoneVault?
    private var request: Ask?
    private var done: (@MainActor (Filled) -> Void)?
    /// Counts what was asked. An answer to anything but the last one is dropped.
    private var turn = 0

    init(_ home: Home? = .shared) { (self.home, vault) = (home, home.map(PhoneVault.init)) }

    /// Calls `done` once at most.
    func start(_ request: Ask, done: @escaping @MainActor (Filled) -> Void) {
        (self.request, self.done) = (request, done)
        look()
    }

    /// The file must be free before iOS puts this to sleep, and for the app.
    func leave() {
        turn += 1
        (request, done, step) = (nil, nil, .looking)
        if let vault { Task { await vault.close() } }
    }

    func look() {
        guard let request else { return }
        if case .fill(_, nil) = request { return stop(String(localized: "Nothing can be filled in, because it isn’t clear which page this is for.")) }
        guard let vault, let home else { return stop(String(localized: "This app was signed without the rights it needs to keep a vault.")) }
        guard let latch = Latch.load(home) else { return stop(String(localized: "Open the Gluon app and enter your password once. After that, you can fill in from here for 14 days.")) }
        run { [self] mine in
            let kept: PhoneVault.Kept
            do { kept = try await latch.open(String(localized: "Fill in from Gluon")) } catch Latch.Shut.failed {
                latch.countFailure(home)
                throw Latch.Shut.failed
            }
            guard mine == turn else { return }
            guard try await vault.look() == .ready else { throw Failure.integrityFailure }
            try await vault.unlock(kept)
            let all = try await Self.find(request, vault)
            guard mine == turn else { return }
            if all.isEmpty { stop(String(localized: "Gluon has nothing for this page. On your Mac, add the page to the sites of an item, then bring a new backup.")) } else { step = .choices(all) }
        }
    }

    func fill(_ choice: Choice) {
        guard let vault, let request, case .choices(let shown) = step, shown.contains(choice) else { return }
        step = .looking
        run { [self] mine in
            let filled: Filled = switch (request, choice) {
            case (.signIn(let s, _), .passkey(let k)): .signedIn(s, credential: k.credential, try await vault.sign(s, k))
            case (.fill(.code, let page?), .login(let l)): .code(try await vault.code(page, l, at: Date()))
            case (.fill(.password, let page?), .login(let l)), (.signIn(_, let page?), .login(let l)): try await Self.password(page, l, vault)
            default: throw Failure.badRequest
            }
            await vault.close()
            guard mine == turn, let done else { return }
            leave()
            done(filled)
        }
    }

    private static func password(_ page: PhoneVault.Page, _ l: PhoneVault.Login, _ vault: PhoneVault) async throws -> Filled {
        let r = try await vault.password(page, l)
        return .password(user: r.user, password: r.password)
    }
    /// Passkeys first, then passwords. A page where no password may go can still take a passkey.
    private static func find(_ request: Ask, _ vault: PhoneVault) async throws -> [Choice] {
        func logins(_ w: Wanted, _ page: PhoneVault.Page?) async throws -> [Choice] {
            guard let page else { return [] }
            do { return try await vault.logins(w, page).map(Choice.login) } catch Failure.badSite { return [] }
        }
        switch request {
        case .fill(let w, let page): return try await logins(w, page)
        case .signIn(let s, let page):
            let keys = try await vault.passkeys(s).map(Choice.passkey)
            return keys + (try await logins(.password, page))
        }
    }

    private func stop(_ why: String, canRetry: Bool = false) { step = .stopped(why, canRetry: canRetry) }

    private func run(_ act: @escaping @MainActor (Int) async throws -> Void) {
        turn += 1
        let mine = turn
        step = .looking
        Task {
            do { try await act(mine) } catch {
                await vault?.close()
                guard mine == turn else { return }
                switch error {
                case Latch.Shut.over:
                    if let home { Latch.remove(home) }
                    stop(String(localized: "Open the Gluon app and enter your password once. After that, you can fill in from here for 14 days."))
                case Latch.Shut.cancelled, Latch.Shut.failed: stop(String(localized: "It wasn’t confirmed that it’s you, so nothing was filled in."), canRetry: true)
                default: stop(said(error), canRetry: true)
                }
            }
            // The sheet went away in the middle of it.
            if mine != turn, request == nil { await vault?.close() }
        }
    }
}
