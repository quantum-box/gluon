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
    public private(set) var working = false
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

    private let folder: URL
    private let transport: any VaultTransport
    private let clipboard: any Clipboard
    private let now: @MainActor () -> Date
    private var client: VaultClient?
    private var session: VaultClient.Session?
    /// Counts locks. A result that comes back after one belongs to the past and is dropped, and so is
    /// whatever a view shown before it still holds.
    public private(set) var locks = 0
    /// A rescue is one step from being done, so leaving the Mac now matters as much as when open.
    public private(set) var examined = false
    private var starting = false
    public private(set) var unlockedAt: ContinuousClock.Instant?

    public init(folder: URL, clipboard: any Clipboard, transport: any VaultTransport = LocalTransport(), now: @escaping @MainActor () -> Date = { Date() }) {
        (self.folder, self.clipboard, self.transport, self.now) = (folder, clipboard, transport, now)
    }

    // MARK: Opening and locking

    public func start() async {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        lock()
        refused = nil
        if let client { try? client.close() }
        client = nil
        do {
            let (folder, transport) = (folder, transport)
            let (client, situation) = try await background { try VaultClient.open(folder, through: transport) }
            self.client = client
            phase = switch situation {
            case .nothingYet: .new
            case .ready: .locked
            case .needsRescue: .needsRescue
            }
        } catch {
            phase = .unavailable(Self.describe(error))
        }
    }

    public func create(password: String, startingOver: Bool = false) async throws {
        do {
            try await build(password) { try $0.create(password: password, startingOver: startingOver) }
        } catch Failure.alreadyExists {
            await start() // the first look is out of date; show what is really there
            throw Failure.alreadyExists
        }
    }

    /// Opens the new vault, unless something asked to lock while it was being made.
    private func build(_ password: String, _ work: @escaping @Sendable (VaultClient) throws -> Void) async throws {
        let before = locks
        try await run(work)
        (phase, refused, examined) = (.locked, nil, false)
        guard before == locks else { throw Failure.sessionExpired }
        try await unlock(.password(password))
    }

    public func unlock(_ credential: Credential) async throws {
        let client = try ready()
        let before = locks
        do {
            let (session, status, items, origin) = try await busy {
                let (s, status) = try client.unlock(credential)
                return (s, status, try client.items(s), try client.origin(s))
            }
            guard before == locks else { throw Failure.sessionExpired }
            (self.session, self.status, self.origin) = (session, status, origin)
            self.items = Self.sorted(items)
            refused = nil
        } catch {
            // The vault may have opened although the window did not. Nothing else would close it.
            if error as? Failure != .busy { try? client.lock() }
            if let f = error as? Failure, [.rollbackRejected, .integrityFailure, .anchorMissing, .unsupportedFormat, .resourceLimit].contains(f) { refused = f }
            throw error
        }
        unlockedAt = .now
        phase = .open
    }

    /// What is on screen goes first. `waiting` returns only when the keys are gone, for when the Mac
    /// is about to sleep; otherwise a long operation would freeze the window with secrets still drawn.
    public func lock(waiting: Bool = false) {
        locks += 1
        (session, unlockedAt, items, search, selection, examined) = (nil, nil, [], "", nil, false)
        hide()
        clipboard.clearOurs()
        if phase == .open { phase = .locked }
        guard let client else { return }
        if waiting || !working { try? client.lock() } else { DispatchQueue.global(qos: .userInteractive).async { try? client.lock() } }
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

    public func refreshCode() async throws { _ = try await currentCode() }

    /// The code of the item selected now, whatever is selected when it arrives.
    private func currentCode() async throws -> String? {
        guard let item = selected, item.hasCode else { return nil }
        let time = now()
        let c = try await run(quietly: true) { try $0.oneTimeCode($1, item.id, at: time) }
        if selection == item.id { code = OneTimeCode(text: c.code, until: time.addingTimeInterval(Double(c.secondsLeft))) }
        return c.code
    }

    public func copy(_ part: SecretPart) async throws {
        guard let item = selected else { return }
        clipboard.put(try await secret(item, part), secret: true)
    }
    public func copyCode() async throws {
        if let text = try await currentCode() { clipboard.put(text, secret: true) }
    }
    public func copy(username: String) { clipboard.put(username, secret: false) }

    public func notes(of item: Item) async throws -> String {
        item.hasNotes ? try await secret(item, .notes) : ""
    }
    private func secret(_ item: Item, _ part: SecretPart) async throws -> String {
        try await run(quietly: true) { try $0.reveal($1, item.id, part) }
    }

    public func add(_ kind: Kind, _ patch: Patch, request: UUID) async throws {
        let (id, confirmed) = try await run { try $0.add($1, request: request, kind, patch) }
        note(confirmed)
        try await refresh()
        (search, selection) = ("", id)
    }
    public func edit(_ item: Item, _ patch: Patch) async throws {
        note(try await run { try $0.edit($1, item, patch) })
        hide()
        try await refresh()
    }
    public func delete(_ item: Item) async throws {
        note(try await run { try $0.delete($1, item) })
        selection = nil
        try await refresh()
    }

    /// Saved, but the independent note is behind: the banner explains why the next change will wait.
    private func note(_ confirmed: Bool) { if !confirmed { status = .unconfirmed } }

    private func refresh() async throws {
        items = Self.sorted(try await run { try $0.items($1) })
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
        note(try await run { try $0.confirmRecovery($1, typed: typed) })
    }

    public func prepareRotation(_ c: Credential) async throws -> String { try await run { try $0.prepareRotation($1, c) } }
    public func rotate(typed: String, newPassword: String) async throws {
        guard let session else { throw Failure.sessionExpired }
        let client = try ready()
        do {
            // Goes on during a lock, so its result is told whatever happened meanwhile.
            let finished = try await busy { try client.rotate(session, typed: typed, newPassword: newPassword) }
            lock()
            notice = finished
                ? "鍵を入れ替えました。新しいパスワードで開いてください。前に作ったバックアップは、昔のパスワードで開けるままです。要らなければ消してください。"
                : "鍵は入れ替わりましたが、仕上げが残っています。新しいパスワードで開くと続けます。"
        } catch {
            // Past the first checks a replacement always ends locked, also when it failed.
            try? await refresh()
            if phase == .locked { notice = Self.afterFailedRotation(error) }
            throw error
        }
    }

    private static func afterFailedRotation(_ error: any Error) -> String {
        error as? Failure == .indeterminate
            ? "鍵が入れ替わったか確認できません。新しいパスワードで開かなければ、今までのパスワードを試してください。復旧コードの紙は、どちらも捨てないでください。"
            : "鍵は入れ替わっていません。今までのパスワードで開いてください。さっき書いた新しい復旧コードは使えません。\n理由: \(describe(error))"
    }

    public func cancelRotation() async throws {
        try await run { try $0.cancelRotation($1) }
        status = .normal
    }

    public func backup(to file: URL, _ c: Credential) async throws -> Report { try await run { try $0.backup($1, to: file, c) } }
    public func verifyBackup(_ file: URL, _ c: Credential) async throws -> Report { try await run { try $0.verifyBackup(file, c) } }
    public func restore(_ file: URL, _ c: Credential, newPassword: String, settingAside: Bool = false) async throws {
        try await build(newPassword) { _ = try $0.restore(file, c, newPassword: newPassword, settingAside: settingAside) }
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
        try await build(newPassword) { try $0.rescue(r, c, newPassword: newPassword) }
    }

    public func previewImport(_ file: URL) async throws -> ImportPreview { try await run { try $0.previewImport($1, file) } }
    public func commitImport(request: UUID) async throws {
        note(try await run { try $0.commitImport($1, request: request) })
        try await refresh()
    }

    // MARK: Running

    private func ready() throws -> VaultClient {
        guard let client else { throw Failure.notFound }
        return client
    }

    private func run<T: Sendable>(quietly: Bool = false, _ work: @escaping @Sendable (VaultClient) throws -> T) async throws -> T {
        let client = try ready()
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
private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result(catching: work)) }
    }
}
