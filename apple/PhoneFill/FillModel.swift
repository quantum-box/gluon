import CryptoKit
import Foundation
import GluonCore
import Observation

/// What the sheet over another app shows. It holds the vault itself, from the face or the finger until something is
/// filled in or saved, or the sheet goes away.
@MainActor @Observable final class FillModel {
    /// What iOS asks for.
    enum Ask: Sendable {
        /// Without a page if iOS did not say where this is for.
        case fill(Wanted, PhoneVault.Page?)
        /// A site that takes a passkey mostly takes a password too, and iOS asks only once.
        case signIn(PhoneVault.SignIn, orAt: PhoneVault.Page?)
        case create(PhoneVault.NewPasskey)
        case save(Typed)
        /// Into any field, which iOS says nothing about. So only what belongs to no site: a card or an address.
        case insert
        var saves: Bool {
            switch self {
            case .create, .save: true
            case .fill, .signIn, .insert: false
            }
        }
    }
    /// What the owner typed somewhere, or had made there.
    struct Typed: Sendable, Equatable {
        /// Nil for an app that belongs to no site, or not that iOS knows.
        let page: PhoneVault.Page?
        /// What iOS calls the place.
        let name: String
        let user: String
        let password: String
        /// Same for all that iOS says of one visit to a form.
        let visit: String
    }
    enum Choice: Hashable, Identifiable, Sendable {
        case login(PhoneVault.Login)
        case passkey(PhoneVault.Passkey)
        var id: Self { self }
        var item: Data {
            switch self {
            case .login(let l): l.id
            case .passkey(let k): k.id
            }
        }
    }
    /// One text of a card or an address.
    struct Piece: Hashable, Identifiable, Sendable {
        let name: String
        /// Nil for the name on it.
        let part: SecretPart?
        var id: Self { self }
    }
    enum Step: Equatable {
        case looking
        /// Nothing is opened yet.
        case offer(site: String, user: String, isPasskey: Bool)
        case choices([Choice])
        /// Whose password it may be. It can also become an item of its own.
        case replace([PhoneVault.Login])
        case cards([Item])
        case pieces(Item, [Piece])
        /// It is on the disk.
        case sending
        case stopped(String, canRetry: Bool)
    }
    enum Filled: Sendable {
        case password(user: String, password: String)
        case code(String)
        case signedIn(PhoneVault.SignIn, credential: Data, PhoneVault.Signed)
        case created(PhoneVault.NewPasskey, credential: Data, attestation: Data)
        /// The owner agreed to tell the site that there is a passkey here already.
        case excluded
        case saved
        case text(String)
    }

    private(set) var step = Step.looking
    private let home: Home?
    private let vault: PhoneVault?
    private var request: Ask?
    /// The item whose name the owner chose above the keyboard.
    private var wanted: Data?
    /// The saved site of that name. Whether it is the page that is open, only iOS has compared.
    var suggestedFor: String? {
        guard wanted != nil, case .fill(_, .address(let site)?) = request else { return nil }
        return Site(url: site).parts.host
    }
    private var done: (@MainActor (Filled) -> Void)?
    /// Counts what was asked. An answer to anything but the last one is dropped.
    private var turn = 0
    private let syncer: Syncer?
    /// What was saved last, for as long as iOS keeps this program. It tells of a password that it had us make when that is
    /// filled in, and again when the form is gone.
    private static var lastSaved: Data?

    init(_ home: Home? = .shared, _ syncer: Syncer? = .built()) { (self.home, vault, self.syncer) = (home, home.map(PhoneVault.init), syncer) }

    var saves: Bool { request?.saves ?? false }
    static func isSaved(_ t: Typed) -> Bool { lastSaved == digest(t) }
    private static func digest(_ t: Typed) -> Data {
        var h = SHA256()
        for part in [t.visit, t.user, t.password] { h.update(data: Data(SHA256.hash(data: Data(part.utf8)))) }
        return Data(h.finalize())
    }

    /// Calls `done` once at most.
    func start(_ request: Ask, item: Data? = nil, done: @escaping @MainActor (Filled) -> Void) {
        (self.request, self.done, wanted) = (request, done, item)
        switch request {
        case .fill, .signIn, .insert: look()
        case .create(let n):
            do { try PhoneVault.check(n) } catch { return stop(String(localized: "Gluon can’t make the kind of passkey that this site asks for.")) }
            step = .offer(site: n.site, user: n.userName, isPasskey: true)
        case .save(let t): step = .offer(site: t.name, user: t.user, isPasskey: false)
        }
    }

    /// The file must be free before iOS puts this to sleep, and for the app.
    func leave() {
        turn += 1
        (request, done, wanted, step) = (nil, nil, nil, .looking)
        syncer?.stop()
        if let vault { Task { await vault.close() } }
    }

    /// Asks the owner, and opens the vault. To save something, only after they have agreed to what is offered.
    func look() {
        guard let request else { return }
        if case .fill(_, nil) = request { return stop(String(localized: "Nothing can be filled in, because it isn’t clear which page this is for.")) }
        guard let vault, let home else { return stop(String(localized: "This app was signed without the rights it needs to keep a vault.")) }
        guard let latch = Latch.load(home) else { return stop(String(localized: "Open the Gluon app and enter your password once. After that, you can fill in from here for 14 days.")) }
        run { [self] mine in
            let kept: PhoneVault.Kept
            do { kept = try await latch.open(request.saves ? String(localized: "Save in Gluon") : String(localized: "Fill in from Gluon")) } catch Latch.Shut.failed {
                latch.countFailure(home)
                throw Latch.Shut.failed
            }
            guard mine == turn else { return }
            guard try await vault.look() == .ready else { throw Failure.integrityFailure }
            try await vault.unlock(kept)
            switch request {
            case .create(let n): return try await create(n, vault, mine)
            case .save(let t): return try await save(t, vault, mine)
            case .insert:
                let all = try await vault.items().filter { [.card, .address].contains($0.kind) && !$0.damaged && !$0.shelf.isAway }
                guard mine == turn else { return }
                if all.isEmpty { stop(String(localized: "Gluon has no card and no address yet. Add one in the app.")) } else { step = .cards(Order.name.sorted(all)) }
                return
            case .fill, .signIn: break
            }
            let found = try await Self.find(request, vault)
            guard mine == turn else { return }
            let named = found.filter { $0.item == wanted }
            let all = named.isEmpty ? found : named
            if all.isEmpty { stop(String(localized: "Gluon has nothing for this page. Add the page to the sites of an item in Gluon.")) } else { step = .choices(all) }
            // Here the browser vouches for the site, so the choice is already made.
            if case .signIn = request, named.count == 1 { fill(named[0]) }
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
            await finish(filled, vault, mine)
        }
    }
    private func finish(_ filled: Filled, _ vault: PhoneVault, _ mine: Int) async {
        await vault.close()
        guard mine == turn, let done else { return }
        leave()
        done(filled)
    }

    // MARK: Saving

    /// A backup from the Mac would undo what is changed in a mere copy.
    private func needsSync(_ vault: PhoneVault) async throws -> Bool {
        if try await vault.syncs() { return false }
        await vault.close()
        return true
    }
    private static var onlyCopy: String { String(localized: "Nothing was saved. This iPhone only has a copy from your Mac, and the next one would replace it. Turn on sync in the Gluon app, then you can save here.") }

    private func create(_ n: PhoneVault.NewPasskey, _ vault: PhoneVault, _ mine: Int) async throws {
        if try await needsSync(vault) { if mine == turn { stop(Self.onlyCopy) }; return }
        guard mine == turn else { return }
        switch try await vault.make(n) {
        case .excluded: await finish(.excluded, vault, mine)
        case .passkey(let credential, let attestation):
            await send(vault, mine)
            await finish(.created(n, credential: credential, attestation: attestation), vault, mine)
        }
    }

    private func save(_ t: Typed, _ vault: PhoneVault, _ mine: Int) async throws {
        if try await needsSync(vault) { if mine == turn { stop(Self.onlyCopy) }; return }
        var all = [PhoneVault.Login]()
        if let page = t.page { do { all = try await vault.logins(.password, page) } catch Failure.badSite {} } else {
            // Nothing tells whose app it is, but what was saved from here before has its name.
            all = try await vault.items().filter { $0.kind == .login && !$0.damaged && !$0.shelf.isAway && $0.sites.isEmpty && $0.title == t.name }
                .map { .init(id: $0.id, revision: $0.revision, title: $0.title, username: $0.username) }
        }
        for l in all where l.username.isEmpty || t.user.isEmpty || Self.same(l.username, t.user) {
            guard try await vault.reveal(l.id, .secret) == t.password else { continue }
            // It is there. Made for the form before the name was typed, it may still lack that.
            if l.username.isEmpty, !t.user.isEmpty { try await change(l, vault) { $0.username = t.user } }
            return await saved(t, vault, mine)
        }
        let meant = t.user.isEmpty ? all : all.filter { Self.same($0.username, t.user) }
        guard mine == turn else { return }
        if meant.isEmpty { try await add(t, vault, mine) } else { step = .replace(meant) }
    }
    /// The one that was chosen gets the new password, and keeps the old one as an earlier one. Nil is for a new item.
    func keep(_ one: PhoneVault.Login?) {
        guard let vault, case .save(let t) = request, case .replace(let shown) = step, one.map(shown.contains) ?? true else { return }
        step = .looking
        run { [self] mine in
            guard let one else { return try await add(t, vault, mine) }
            try await change(one, vault) { $0.secret = t.password }
            await saved(t, vault, mine)
        }
    }
    private func change(_ l: PhoneVault.Login, _ vault: PhoneVault, _ what: (inout Patch) -> Void) async throws {
        guard let item = try await vault.items().first(where: { $0.id == l.id }), item.revision == l.revision else { throw Failure.revisionConflict }
        var p = Patch()
        what(&p)
        try await vault.edit(item, p)
    }
    private func add(_ t: Typed, _ vault: PhoneVault, _ mine: Int) async throws {
        var p = Patch()
        (p.title, p.username, p.secret) = (t.name, t.user, t.password)
        if let page = t.page, let origin = try PhoneVault.origin(page) { p.sites = [Site(url: origin)] }
        _ = try await vault.add(.login, p, request: UUID())
        await saved(t, vault, mine)
    }
    private func saved(_ t: Typed, _ vault: PhoneVault, _ mine: Int) async {
        Self.lastSaved = Self.digest(t)
        await send(vault, mine)
        await finish(.saved, vault, mine)
    }
    private func send(_ vault: PhoneVault, _ mine: Int) async {
        guard let syncer, mine == turn else { return }
        step = .sending
        await syncer.send(from: vault)
    }
    private static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }

    // MARK: Cards and addresses

    func open(_ item: Item) {
        guard case .cards(let shown) = step, shown.contains(item) else { return }
        var all = item.hasSecret ? [Piece(name: item.name(of: .secret), part: .secret)] : []
        if !item.username.isEmpty { all.append(Piece(name: item.kind.usernameName, part: nil)) }
        // Others could be anything, such as the PIN of a card, which no page may ever get.
        all += item.fields.enumerated().filter { item.kind.part(named: $1.name) != nil }.map { i, _ in Piece(name: item.name(of: .field(i)), part: .field(i)) }
        step = .pieces(item, all)
    }
    func insert(_ piece: Piece) {
        guard let vault, case .insert = request, case .pieces(let item, let shown) = step, shown.contains(piece) else { return }
        step = .looking
        run { [self] mine in
            var text = item.username
            if let part = piece.part { text = try await vault.reveal(item.id, part) }
            // Many pages take no spaces in it.
            if item.kind == .card, piece.part == .secret { text = text.filter { !$0.isWhitespace && $0 != "-" } }
            await finish(.text(text), vault, mine)
        }
    }

    // MARK: Filling in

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
        case .create, .save, .insert: return []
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
                case Latch.Shut.cancelled, Latch.Shut.failed:
                    stop(saves ? String(localized: "It wasn’t confirmed that it’s you, so nothing was saved.") : String(localized: "It wasn’t confirmed that it’s you, so nothing was filled in."), canRetry: true)
                default: stop(said(error), canRetry: true)
                }
            }
            // The sheet went away in the middle of it.
            if mine != turn, request == nil { await vault?.close() }
        }
    }
}
