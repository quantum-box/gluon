import Foundation
import Observation

public enum Phase: Equatable, Sendable {
    case starting
    case new
    case locked
    case open
    /// The vault or its independent note is missing. Never treated as a first start.
    case needsRescue
    case unavailable(String)
}

/// Everything the window shows. Holds no key, and forgets every secret it was given on lock.
@MainActor @Observable
public final class AppModel {
    public private(set) var phase = Phase.starting
    public private(set) var status = Status.normal
    public private(set) var origin: Freshness?
    public private(set) var items: [Item] = []
    public private(set) var revealed: [SecretPart: String] = [:]
    public private(set) var code: OneTimeCode?
    /// What was signed under a rule, and what was refused, the latest first. Empty until it is asked for.
    public private(set) var activity: [Use] = []
    public private(set) var working = false
    /// Whether the locked vault can be opened by Touch ID.
    public private(set) var touchID = false
    /// Shown once, also after a lock.
    public var notice: String?
    /// Why the vault itself, not the password, was refused at the last attempt.
    public private(set) var refused: Failure?
    public var search = ""
    public var selection: Data? {
        didSet { if selection != oldValue { hide() } }
    }

    public struct OneTimeCode: Equatable, Sendable {
        public let text: String
        public let until: Date
    }

    private let now: @MainActor () -> Date
    private let client: VaultClient
    private var session: VaultClient.Session?
    /// The last one that the agent ended. The news can arrive before the answer that opened it.
    private var ended: UInt64?
    /// Asking the agent to lock. Whatever comes next waits for it.
    private var closing: Task<Void, Never>?
    /// Counts locks. A result that comes back after one belongs to the past and is dropped, and so is
    /// whatever a view shown before it still holds.
    public private(set) var locks = 0
    /// A rescue is one step from being done, so leaving the Mac now matters as much as when open.
    public private(set) var examined = false
    private var starting = false

    public init(_ transport: any VaultTransport, now: @escaping @MainActor () -> Date = { Date() }) {
        (client, self.now) = (VaultClient(transport), now)
        transport.onNews { [weak self] news in Task { @MainActor in await self?.hear(news) } }
    }

    // MARK: Opening and locking

    /// Shows what the agent has now. It may still be open from before this window was.
    public func start() async {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        forget()
        refused = nil
        await closing?.value
        let before = locks
        do {
            let client = client
            let look = try await background { try client.look(again: true) }
            touchID = look.touchID
            if let c = look.change { notice = Self.outcome(c.op, c.result) }
            if let session = look.open {
                try await show(session, unless: before)
            } else {
                phase = switch look.situation {
                case .nothingYet: .new
                case .ready: .locked
                case .needsRescue: .needsRescue
                }
            }
        } catch Failure.sessionExpired {
            phase = .locked // it was closed while we looked
        } catch {
            phase = .unavailable(Self.describe(error))
        }
    }

    /// For the locked screen. Does not disturb a vault that was refused. If another program has opened the
    /// vault, the window shows that: it must not say locked, and the owner must be able to lock it here.
    public func refreshTouchID() async {
        await closing?.value
        let client = client
        let look = try? await background { try client.look(again: false) }
        touchID = look?.touchID ?? false
        if look?.open != nil, phase == .locked, !working { await start() }
    }

    public func create(password: String, startingOver: Bool = false) async throws {
        do {
            try await build(.create, password) { try $0.create(password: password, startingOver: startingOver) }
        } catch Failure.alreadyExists {
            await start() // the first look is out of date; show what is really there
            throw Failure.alreadyExists
        }
    }

    /// Opens the new vault, unless something asked to lock while it was being made.
    private func build(_ op: Op, _ password: String, _ work: @escaping @Sendable (VaultClient) throws -> Void) async throws {
        let before = locks
        do { try await run(work) } catch {
            if Self.isUnclear(op, error) {
                if error as? Failure != .unreachable { await start() } // the new vault may be in use already
                if phase != .new { notice = Self.outcome(op, .failure(error)) }
            }
            throw error
        }
        (phase, refused, examined) = (.locked, nil, false)
        do {
            guard before == locks else { throw Failure.sessionExpired }
            try await unlock(.password(password))
        } catch {
            notice = Self.outcome(op, .success(true))
            throw error
        }
    }

    public func unlock(_ credential: Credential) async throws {
        try await open { try $0.unlock(credential) }
    }
    public func unlockByTouch() async throws {
        try await open { try $0.unlockByTouch() }
    }

    private func open(_ work: @escaping @Sendable (VaultClient) throws -> VaultClient.Session) async throws {
        let before = locks
        do {
            let session = try await run(work)
            try await show(session, unless: before)
            refused = nil
        } catch {
            // The vault may have opened although the window did not. Nothing else would close it.
            if error as? Failure != .busy {
                close()
                await closing?.value
            }
            if let f = error as? Failure, [.rollbackRejected, .integrityFailure, .anchorMissing, .unsupportedFormat, .resourceLimit].contains(f) { refused = f }
            throw error
        }
    }

    private func show(_ session: VaultClient.Session, unless before: Int) async throws {
        let client = client
        let (items, state) = try await background { (try client.items(session), try client.state(session)) }
        guard before == locks, ended != session.number else { throw Failure.sessionExpired }
        (self.session, status, origin, self.items) = (session, state.status, state.origin, Self.sorted(items))
        phase = .open
    }

    /// What is on screen goes first; the agent may be in the middle of something long.
    public func lock() {
        forget()
        close()
    }

    private func forget() {
        locks += 1
        (session, items, activity, search, selection, examined) = (nil, [], [], "", nil, false)
        hide()
        if phase == .open { phase = .locked }
    }

    private func close() {
        let (client, before) = (client, closing)
        closing = Task {
            await before?.value
            try? await background { try client.lock() }
        }
    }

    private func hear(_ news: AgentNews) async {
        switch news {
        case .lost:
            forget()
            phase = .unavailable("Gluonの本体との接続が切れました。保管庫はロックされています")
        case .ended(let session):
            ended = session
            if session == self.session?.number || examined && self.session == nil { forget() }
        case .opened:
            // What the window is doing may end with the vault open or locked, so look only after it.
            while working || starting { try? await Task.sleep(for: .milliseconds(100)) }
            if phase == .locked { await refreshTouchID() }
        case .changed:
            while working || starting { try? await Task.sleep(for: .milliseconds(100)) }
            if phase == .open { try? await refresh() }
        }
    }

    // MARK: Items

    public var shown: [Item] {
        let words = search.split(separator: " ")
        return items.filter { i in
            let all = [i.title, i.username] + i.sites.map(\.url)
            return words.allSatisfy { w in all.contains { $0.localizedStandardContains(w) } }
        }
    }
    public var selected: Item? { items.first { $0.id == selection } }

    public func reveal(_ part: SecretPart) async throws {
        guard let item = selected else { return }
        let text = try await secret(item, part)
        if selection == item.id { revealed[part] = text }
    }
    public func hide(_ part: SecretPart) { revealed[part] = nil }

    private func hide() { (revealed, code) = ([:], nil) }

    public func revealCode() async throws {
        guard let item = selected, item.hasCode else { return }
        let time = now()
        let c = try await run(quietly: true) { try $0.oneTimeCode($1, item.id) }
        if selection == item.id { code = OneTimeCode(text: c.code, until: time.addingTimeInterval(Double(c.secondsLeft))) }
    }

    public func copy(_ part: SecretPart) async throws {
        guard let item = selected else { return }
        try await run(quietly: true) { try $0.copy($1, item.id, part) }
    }
    public func copyCode() async throws {
        guard let item = selected else { return }
        try await run(quietly: true) { try $0.copyCode($1, item.id) }
    }

    public func notes(of item: Item) async throws -> String {
        item.hasNotes ? try await secret(item, .notes) : ""
    }
    private func secret(_ item: Item, _ part: SecretPart) async throws -> String {
        try await run(quietly: true) { try $0.reveal($1, item.id, part) }
    }

    public func add(_ kind: Kind, _ patch: Patch, request: UUID) async throws {
        let id = try await run { try $0.add($1, request: request, kind, patch) }
        try await refresh()
        (search, selection) = ("", id)
    }
    public func edit(_ item: Item, _ patch: Patch) async throws {
        guard patch != Patch() else { return }
        try await run { try $0.edit($1, item, patch) }
        hide()
        try await refresh()
    }
    public func delete(_ item: Item) async throws {
        try await run { try $0.delete($1, item) }
        selection = nil
        try await refresh()
    }

    // MARK: Signing for git

    public func makeSSHKey(title: String) async throws {
        let id = try await run { try $0.makeSSHKey($1, title: title) }
        try await refresh()
        (search, selection) = ("", id)
    }
    /// A new rule, or a changed one of the item's. The agent asks the owner with all of it.
    public func allow(_ rule: Rule, for item: Item) async throws {
        try await run { try $0.allow($1, item, rule) }
        try await refresh()
    }
    public func remove(_ rule: Rule, from item: Item) async throws {
        try await run { try $0.remove($1, item, rule) }
        try await refresh()
    }
    public func refreshActivity() async throws { activity = try await run(quietly: true) { try $0.activity($1) } }

    /// Also the status: a change may be saved although the independent note is behind.
    private func refresh() async throws {
        let (items, state) = try await run { (try $0.items($1), try $0.state($1)) }
        (self.items, status, origin) = (Self.sorted(items), state.status, state.origin)
    }

    private static func sorted(_ items: [Item]) -> [Item] {
        items.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id.lexicographicallyPrecedes($1.id) : order == .orderedAscending
        }
    }

    // MARK: Looking after the vault

    public func suggestPassword() async throws -> String { try await run { try $0.suggestPassword() } }
    public func isStrong(_ password: String) async throws -> Bool { try await run(quietly: true) { try $0.isStrong(password) } }

    public func prepareRecovery(_ c: Credential) async throws -> String { try await run { try $0.prepareRecovery($1, c) } }
    public func confirmRecovery(typed: String) async throws {
        try await changeKeys(.confirmRecovery) { try $0.confirmRecovery($1, typed: typed) }
    }

    public func prepareRotation(_ c: Credential) async throws -> String { try await run { try $0.prepareRotation($1, c) } }
    public func rotate(typed: String, newPassword: String) async throws {
        try await changeKeys(.rotate) { try $0.rotate($1, typed: typed, newPassword: newPassword) }
    }

    /// Goes on during a lock, so its result is told whatever happened meanwhile.
    private func changeKeys(_ op: Op, _ work: @escaping @Sendable (VaultClient, VaultClient.Session) throws -> Bool) async throws {
        guard let session else { throw Failure.sessionExpired }
        let client = client
        let result: Result<Bool, any Error>
        do { result = .success(try await busy { try work(client, session) }) } catch { result = .failure(error) }
        if op == .rotate, case .success = result { lock() } else {
            try? await refresh() // finds out whether the vault is still open: a failed replacement may have locked it
        }
        var unclear = false
        if case .failure(let e) = result { unclear = Self.isUnclear(op, e) }
        if phase != .open || unclear { notice = Self.outcome(op, result) }
        _ = try result.get()
    }

    /// Whether it may have been done although an error came back.
    private static func isUnclear(_ op: Op, _ error: any Error) -> Bool {
        switch error as? Failure {
        case nil, .indeterminate, .unreachable: true
        // The vault keeps its old keys then, but a new vault may already have its name.
        case .checkpointUnavailable: op != .rotate && op != .confirmRecovery
        default: false
        }
    }

    /// Tells the owner which password and which paper count now.
    private static func outcome(_ op: Op, _ result: Result<Bool, any Error>) -> String {
        switch (op, result) {
        case (.rotate, .success(true)):
            "鍵を入れ替えました。新しいパスワードで開いてください。前に作ったバックアップは、昔のパスワードで開けるままです。要らなければ消してください。"
        case (.rotate, .success(false)):
            "鍵は入れ替わりましたが、仕上げが残っています。新しいパスワードで開くと続けます。"
        case (.rotate, .failure(let e)) where isUnclear(op, e):
            "鍵が入れ替わったか確認できません。新しいパスワードで開かなければ、今までのパスワードを試してください。復旧コードの紙は、どちらも捨てないでください。"
        case (.rotate, .failure(let e)):
            "鍵は入れ替わっていません。今までのパスワードで開いてください。さっき書いた新しい復旧コードは使えません。\n理由: \(describe(e))"
        case (.confirmRecovery, .success):
            "新しい復旧コードを登録しました。前のコードは使えません。新しいコードの紙を残してください。"
        case (.confirmRecovery, .failure(let e)) where isUnclear(op, e):
            "新しい復旧コードを登録できたか確認できません。紙は、前のものも新しいものも捨てないでください。使うときは新しいコードから試してください。"
        case (.confirmRecovery, .failure(let e)):
            "新しい復旧コードは登録されていません。前のコードがあれば、そのまま使えます。\n理由: \(describe(e))"
        case (_, .success):
            "新しい保管庫ができました。新しいパスワードで開いてください。"
        case (_, .failure(let e)) where isUnclear(op, e):
            "新しい保管庫に替わったか確認できません。新しいパスワードで開かなければ、今までのパスワードを試してください。どちらも捨てないでください。"
        case (_, .failure(let e)):
            "新しい保管庫は作られていません。\n理由: \(describe(e))"
        }
    }

    public func cancelRotation() async throws {
        try await run { try $0.cancelRotation($1) }
        try await refresh()
    }

    public func backup(to file: URL, _ c: Credential) async throws -> Report { try await run { try $0.backup($1, to: file, c) } }
    public func verifyBackup(_ file: URL, _ c: Credential) async throws -> Report { try await run { try $0.verifyBackup(file, c) } }
    public func restore(_ file: URL, _ c: Credential, newPassword: String, settingAside: Bool = false) async throws {
        try await build(.restore, newPassword) { _ = try $0.restore(file, c, newPassword: newPassword, settingAside: settingAside) }
    }

    public func rescuable() async throws -> [Rescuable] { try await run { try $0.rescuable() } }
    public func examine(_ r: Rescuable, _ c: Credential) async throws -> Found {
        let before = locks
        let found = try await run { try $0.examine(r, c) }
        guard before == locks else { throw Failure.sessionExpired }
        examined = true
        return found
    }
    public func rescue(_ r: Rescuable, _ c: Credential, newPassword: String) async throws {
        try await build(.rescue, newPassword) { try $0.rescue(r, c, newPassword: newPassword) }
    }

    public func previewImport(_ file: URL) async throws -> ImportPreview { try await run { try $0.previewImport($1, file) } }
    public func commitImport(request: UUID) async throws {
        try await run { try $0.commitImport($1, request: request) }
        try await refresh()
    }

    // MARK: Running

    private func run<T: Sendable>(quietly: Bool = false, _ work: @escaping @Sendable (VaultClient) throws -> T) async throws -> T {
        await closing?.value
        let client = client
        return quietly ? try await background { try work(client) } : try await busy { try work(client) }
    }

    /// For what belongs to one unlock. If that has ended, the result is dropped and the window locks.
    private func run<T: Sendable>(quietly: Bool = false, _ work: @escaping @Sendable (VaultClient, VaultClient.Session) throws -> T) async throws -> T {
        guard let session else { throw Failure.sessionExpired }
        let before = locks
        do {
            let result = try await run(quietly: quietly) { try work($0, session) }
            guard before == locks else { throw Failure.sessionExpired }
            return result
        } catch Failure.sessionExpired {
            if before == locks { lock() }
            throw Failure.sessionExpired
        }
    }

    private func busy<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        guard !working else { throw Failure.busy }
        working = true
        defer { working = false }
        return try await background(work)
    }

    public static func describe(_ error: any Error) -> String {
        (error as? Failure)?.message ?? Failure.badRequest.message
    }
}

/// The vault blocks its thread, so it does not get one that Swift's tasks share.
package func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result(catching: work)) }
    }
}
