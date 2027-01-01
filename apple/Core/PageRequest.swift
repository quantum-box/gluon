import Foundation

/// One question of our extension beside a page, in Chrome or in Safari. Each of them has a small program of ours to pass
/// it on to the agent.
package struct PageRequest: Equatable, Sendable {
    /// Of what we and the extension say to each other, as in its policy.js. Either of us can be the newer one: the
    /// extension comes and is loaded at other times than the app. Raised whenever the other side could take a
    /// message for something else than it means, or would miss something.
    package static let talk = 7
    package static let messageMax = 4096

    package enum Op: String, Sendable { case available, fill, save, search, made }
    package struct Typed: Equatable, Sendable { let user: String, password: String }
    package let op: Op
    /// None for a search from where there is nothing to fill in.
    let wanted: Wanted?
    /// Only to save it.
    let typed: Typed?
    /// Only passed on: the vault alone reads it.
    let origin: String
    /// The site of the page that holds the frame to fill in, if it is another one. For the owner to see.
    let outer: String?

    package enum Asked: Equatable, Sendable {
        case request(PageRequest)
        /// Whatever it wants, it may mean something else by it. The older one of the two must become newer.
        case byAnOlderOne, byANewerOne
    }

    package static func read(_ m: [String: String]) -> Asked? {
        // Until 0.4.0 the extension sent its own version instead.
        if m["version"] != nil { return .byAnOlderOne }
        guard let theirs = m["talk"].flatMap(Int.init) else { return nil }
        if theirs != talk { return theirs < talk ? .byAnOlderOne : .byANewerOne }
        return PageRequest(m).map(Asked.request)
    }
    /// What the extension is told if it cannot be answered.
    package static let refused = ["error": "refused"]
    package static let reload = ["state": "reload", "error": "reload"]
    package static let update = ["state": "update", "error": "update"]

    private init?(_ m: [String: String]) {
        guard let op = m["op"].flatMap(Op.init), let origin = m["origin"] else { return nil }
        if op == .save || op == .made {
            guard m.count == 5, let user = m["user"], let password = m["password"] else { return nil }
            (self.op, self.origin, outer, wanted, typed) = (op, origin, nil, .password, Typed(user: user, password: password))
            return
        }
        outer = op == .fill ? m["outer"] : nil
        guard m.count == (outer == nil ? 4 : 5) else { return nil }
        typed = nil
        switch m["kind"] {
        case "password": wanted = .password
        case "otp": wanted = .code
        case "card": wanted = .card
        case "address": wanted = .address
        case "none" where op == .search && origin.isEmpty: wanted = nil
        default: return nil
        }
        (self.op, self.origin) = (op, origin)
    }

    package var isForSafari: Bool {
        switch op {
        case .available, .save, .made: true
        case .fill: wanted?.isOfNoSite == true
        case .search: false
        }
    }

    /// Blocks until the agent has answered, which may need the owner.
    package func answer(_ client: FillClient) -> [String: String] {
        let page = outer.map { FillClient.Page.embedded(origin, in: $0) } ?? .address(origin)
        do {
            switch (op, wanted) {
            case (.available, let wanted?):
                switch try client.find(wanted, page).ready {
                case .nothing: return ["state": "no"]
                case .yes: return ["state": "yes"]
                case .locked: return ["state": "locked"]
                case .openGluon: return ["state": "openGluon"]
                }
            case (.fill, .password):
                let r = try client.password(page)
                return ["user": r.username, "password": r.password]
            case (.fill, .code): return ["code": try client.code(page).code]
            case (.fill, .card): return try client.parts(.card, page)
            case (.fill, .address): return try client.parts(.address, page)
            case (.search, _):
                switch try client.search(wanted, page) {
                case .nothing: return ["nothing": "yes"]
                case .login(let user, let password): return ["user": user, "password": password]
                case .code(let code): return ["code": code]
                case .parts(let all): return all
                }
            case (.save, _):
                guard let t = typed else { throw Failure.badRequest }
                try client.save(page, username: t.user, password: t.password)
                return ["saved": "yes"]
            case (.made, _):
                guard let t = typed else { throw Failure.badRequest }
                try client.keepMade(page, password: t.password)
                return ["kept": "yes"]
            case (.available, nil), (.fill, nil): throw Failure.badRequest
            }
        } catch {
            // Only what helps the owner. Everything else looks the same.
            return switch error as? Failure {
            case .openGluon: ["error": "openGluon"]
            case .notFound: ["error": "notFound"]
            default: Self.refused
            }
        }
    }
}
