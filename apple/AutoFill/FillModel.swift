import Foundation
import GluonCore
import Observation

/// What the sheet shows. It decides nothing: the agent says what fits the page, asks the owner, and
/// hands out one value.
@MainActor @Observable
final class FillModel {
    enum Step: Equatable {
        case looking
        /// Whether anything fits is not known before the vault is open.
        case locked
        case choices([FillClient.Choice])
        /// A new passkey for this site and account. Nothing is made yet.
        case offer(site: String, user: String)
        /// The agent's question is on the screen.
        case asking
        case stopped(Stop)
    }

    enum Filled: Equatable, Sendable {
        case password(user: String, password: String)
        case code(String)
        case signedIn(FillClient.Login, FillClient.Signed)
        case created(FillClient.NewPasskey, credential: Data, attestation: Data)
        /// The owner agreed to tell the site that it has a passkey here already.
        case excluded
    }

    /// What macOS asks for.
    enum Ask: Sendable {
        /// Without a page if macOS did not say where this is for.
        case fill(Wanted, FillClient.Page?)
        /// A site that takes a passkey mostly takes a password too, and macOS asks only once.
        case signIn(FillClient.Login, orAt: FillClient.Page?)
        case create(FillClient.NewPasskey)
        /// Chosen under the field, from what we gave macOS. So nothing is left to choose here, only the agent's question.
        case suggested(Wanted, FillClient.Page, item: Data)
        case suggestedSignIn(FillClient.Login, item: Data, credential: Data)
    }

    private(set) var step = Step.looking
    /// Nil for passkeys, which are asked for in another way.
    private(set) var wanted: Wanted? = .password
    private(set) var headline = ""
    /// Why the owner has to choose or open again.
    private(set) var note: String?

    private let connect: @MainActor () -> FillClient
    private var client: FillClient?
    private var request: Ask?
    private var done: (@MainActor (Filled) -> Void)?
    /// Counts what was asked. An answer to anything but the last one belongs to the past and is dropped.
    private var turn = 0
    /// Whether the agent has answered since the last look.
    private var met = false

    /// Every sheet gets a connection of its own.
    init(_ connect: @escaping @MainActor () -> FillClient) { self.connect = connect }

    /// Calls `done` once at most.
    func start(_ request: Ask, done: @escaping @MainActor (Filled) -> Void) {
        leave()
        (wanted, headline) = switch request {
        case .fill(let w, _), .suggested(let w, _, _): (w, L("Fill in \(w.name) from Gluon"))
        case .signIn, .suggestedSignIn: (nil, L("Sign in with Gluon"))
        case .create: (nil, L("Save a Passkey in Gluon"))
        }
        (self.request, self.done, client) = (request, done, connect())
        look()
    }

    /// Whoever closes the sheet also ends the question, and nothing is kept.
    func leave() {
        turn += 1
        client?.cancel()
        (client, request, done, note, step) = (nil, nil, nil, nil, .looking)
    }

    func look() { look(because: nil) }

    private func look(because why: String?) {
        guard let client, let request else { return }
        (step, note, met) = (.looking, nil, false)
        let wanted = wanted
        let find: @Sendable () throws -> (ready: Ready, choices: [FillClient.Choice])
        switch request {
        case .fill(_, nil): return stop(.noPage)
        case .fill(let wanted, let page?): find = { try client.find(wanted, page) }
        case .signIn(let login, let page): find = { try client.everything(for: login, at: page) }
        case .create(let new):
            (step, note) = (.offer(site: new.site, user: new.userName), why)
            return
        case .suggested, .suggestedSignIn: return deliver(request, nil, client)
        }
        ask { try find() } then: { [self] r in
            met = true
            switch r.ready {
            case .yes where !r.choices.isEmpty: (step, note) = (.choices(r.choices), why)
            case .yes, .nothing: stop(.nothing(wanted))
            case .locked: (step, note) = (.locked, why)
            case .openGluon: stop(.failure(.openGluon))
            }
        } or: { [self] in stop(Stop($0, wanted, met: met)) }
    }

    /// Without a choice, only for a locked vault, which the agent opens first, or to make what is offered.
    func fill(_ choice: FillClient.Choice? = nil) {
        guard let client, let request else { return }
        switch (step, choice) {
        case (.locked, nil), (.offer, nil): break
        case (.choices(let shown), let c?) where shown.contains(c): break
        default: return // a second click
        }
        deliver(request, choice, client)
    }

    private func deliver(_ request: Ask, _ choice: FillClient.Choice?, _ client: FillClient) {
        (step, note) = (.asking, nil)
        let suggested = switch request {
        case .suggested, .suggestedSignIn: true
        case .fill, .signIn, .create: false
        }
        ask {
            switch request {
            case .suggested(.code, let page, let item):
                return .code(try client.code(page, item: item).code)
            case .suggested(.password, let page, let item):
                let r = try client.password(page, item: item)
                return .password(user: r.username, password: r.password)
            case .suggestedSignIn(let login, let item, let credential):
                return .signedIn(login, try client.signIn(login, item: item, passkey: credential))
            case .fill(.code, let page?):
                return .code(try client.code(page, item: choice?.item).code)
            case .fill(_, let page?):
                return try client.filled(page, choice)
            case .signIn(_, let page?) where choice != nil && choice?.passkey == nil:
                return try client.filled(page, choice)
            case .signIn(let login, _):
                return .signedIn(login, try client.signIn(login, with: choice))
            case .create(let new):
                do {
                    let r = try client.create(new)
                    return .created(new, credential: r.credential, attestation: r.attestation)
                } catch Failure.alreadyExists { return .excluded }
            case .suggested(.card, _, _), .suggested(.address, _, _), .fill(_, nil): throw Failure.badRequest // never suggested
            }
        } then: { [self] (filled: Filled) in
            let done = done
            leave()
            done?(filled)
        } or: { [self] e in
            switch e {
            // Looking again would ask the owner at once, so that is left to the owner.
            case .notFound where suggested: stop(.stale)
            case _ where suggested: stop(Stop(e, wanted, met: met))
            // The list is out of date, or there was none yet. Looking asks the owner nothing.
            case .chooseOne, .sessionExpired: look(because: e.message)
            case .revisionConflict: look(because: L("The item has changed. Please choose again"))
            // There is no passkey. Now that the vault is open, there may be a password.
            case .notFound where wanted == nil: look(because: nil)
            default: stop(Stop(e, wanted, met: met))
            }
        }
    }

    private func stop(_ why: Stop) { (step, note) = (.stopped(why), nil) }

    private func ask<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T, then: @escaping @MainActor (T) -> Void, or: @escaping @MainActor (Failure) -> Void
    ) {
        turn += 1
        let mine = turn
        Task {
            let result: Result<T, any Error>
            do { result = .success(try await background(work)) } catch { result = .failure(error) }
            guard mine == turn else { return }
            switch result {
            case .success(let r): then(r)
            case .failure(let e): or(e as? Failure ?? .badRequest)
            }
        }
    }
}

/// Why nothing can be filled in now.
enum Stop: Equatable {
    /// Nobody answers. Mostly because Gluon was never set up on this Mac.
    case noAgent
    /// It had answered before.
    case lost
    /// Nil is a passkey, as everywhere here.
    case nothing(Wanted?)
    case noPage
    /// What macOS suggested is no longer in the vault like that.
    case stale
    case refused
    case failure(Failure)

    init(_ f: Failure, _ wanted: Wanted?, met: Bool) {
        self = switch f {
        case .unreachable: met ? .lost : .noAgent
        case .notFound: .nothing(wanted)
        case .notConfirmed: .refused
        default: .failure(f)
        }
    }

    var message: String {
        switch self {
        case .noAgent: L("Gluon’s background helper is not running. Open Gluon, finish the setup, and then try again")
        case .lost: L("The connection to Gluon’s background helper was lost. Nothing was filled in")
        case .nothing(nil): L("Gluon has no passkey and no password for this site")
        case .nothing(let wanted?): L("Gluon has no \(wanted.name) for this page. If you add this page to the sites of an item in Gluon, it appears here")
        case .noPage: L("Nothing can be filled in, because it is not clear which page this is for")
        case .stale: L("The suggestions shown by macOS are out of date. They are renewed when you open Gluon and unlock it. Close this and choose again from the login field")
        case .refused: L("It could not be confirmed that it is you, so nothing was filled in")
        // Its own message speaks of Gluon's window, which also puts it right.
        case .failure(.outdated): L("Gluon’s update is not finished. Open Gluon, and then try again")
        case .failure(let f): f.message
        }
    }

    /// An impostor is never tried again, and the others would only end the same way.
    var canRetry: Bool {
        switch self {
        case .noPage, .stale, .failure(.impostor), .failure(.unsigned), .failure(.badPage), .failure(.badRequest), .failure(.notAllowed),
             .failure(.passkeyNotPossible): false
        default: true
        }
    }
}

extension Wanted {
    var name: String {
        switch self {
        case .password: L("password")
        case .code: L("one-time code")
        case .card: L("card") // never asked for here
        case .address: L("address")
        }
    }
}

private extension FillClient {
    func filled(_ page: Page, _ choice: Choice?) throws -> FillModel.Filled {
        let r = try password(page, item: choice?.item)
        return .password(user: r.username, password: r.password)
    }

    /// Passkeys first, then passwords. A page where no password may go can still take a passkey.
    func everything(for login: Login, at page: Page?) throws -> (ready: Ready, choices: [Choice]) {
        var all = try passkeys(for: login)
        guard let page, all.ready == .yes || all.ready == .nothing else { return all }
        do {
            let more = try find(.password, page)
            switch more.ready {
            case .yes: all = (.yes, all.choices + more.choices)
            case .nothing: break
            case .locked, .openGluon: return more // it was locked in between
            }
        } catch Failure.badPage {}
        return all
    }
}
