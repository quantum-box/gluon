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
    public private(set) var phase = Phase.starting {
        // There is a vault now, or it is not known. The first run would say that nothing was made.
        didSet { if oldValue == .new, phase != .new, let job, job.kind == .firstRun, !job.committing { self.job = nil } }
    }
    public private(set) var status = Status.normal
    public private(set) var origin: Freshness?
    public private(set) var items: [Item] = [] {
        didSet {
            index = Index(items)
            if case .tag(let t) = filter, !tags.contains(t) { filter = .all }
            look()
            quick.look()
        }
    }
    /// What the list shows without a search.
    public var filter = Filter.all {
        didSet {
            guard filter != oldValue else { return }
            look()
            if selection == nil || !shown.contains(where: { $0.id == selection }) { selection = search.isEmpty ? nil : shown.first?.id }
        }
    }
    /// How the list is sorted. Kept for the next time.
    public var order: Order {
        didSet {
            guard order != oldValue else { return }
            store?.set(order.rawValue, forKey: Self.orderKey)
            items = order.sorted(items)
        }
    }
    /// The passwords that could be better. Worked out by the vault when the window asks for it.
    public private(set) var reviews: [Data: Review] = [:] { didSet { if reviews != oldValue, filter == .attention || filter == .codes { look() } } }
    private var leaked: Set<Data> = []
    /// The vaults that the items are sorted into.
    public private(set) var spaces = [Space()]
    /// Those whose items this Mac fills in nowhere by itself, and the search from any app leaves out.
    public private(set) var quiet: Set<String> = []
    /// Whether Gluon may ask on the internet about leaks. Off until the owner says so.
    public var findsLeaks: Bool {
        didSet {
            guard findsLeaks != oldValue else { return }
            store?.set(findsLeaks, forKey: Self.leaksKey)
            if !findsLeaks { leaked = []; for id in reviews.keys { reviews[id]?.isLeaked = false } }
        }
    }
    private static let leaksKey = "findsLeaks"
    private func look() {
        listed = items.filter(isListed).count
        shown = index.found(search).filter(isListed)
    }
    /// How many the list would show without a search.
    public private(set) var listed = 0
    @ObservationIgnored private var index = Index([])
    /// What the search finds. Worked out once for each change, because one key press asks for it many times.
    public private(set) var shown: [Item] = []
    public private(set) var revealed: [SecretPart: String] = [:]
    public private(set) var code: OneTimeCode?
    /// What was signed under a rule, and what was refused, the latest first. Empty until it is asked for.
    public private(set) var activity: [Use] = []
    public private(set) var working = false
    /// Whether the locked vault can be opened by Touch ID.
    public private(set) var touchID = false
    /// What the owner chose about locking. Nil until the agent has told.
    public private(set) var rules: Rules?
    /// The backups that the agent makes on its own. Nil until it has told.
    public private(set) var backups: Backups?
    private var hasTouch = false
    /// Nil until the agent has told.
    public private(set) var phone: PhoneState?
    /// How the open vault stands with other devices. Nil until the agent has told, and while locked.
    public private(set) var sync: SyncState?
    /// The people whom the owner shares items with. Empty without sync.
    public private(set) var sharing = Sharing()
    /// Touch ID is there and wanted, but the password has to come first.
    public var touchLater: Bool { !touchID && hasTouch && rules?.touch == true }
    /// The owner's passkey for Gluon itself, as the agent knows it.
    public private(set) var ownPasskey = OwnPasskey()
    /// macOS's way to it.
    @ObservationIgnored public var passkeys: (any PasskeySheet)?
    /// The small search that opens from any app.
    @ObservationIgnored public private(set) lazy var quick = Quick(self)
    /// Puts it on the screen.
    @ObservationIgnored public var showQuick: @MainActor () -> Void = {}
    func found(_ text: String) -> [Item] { index.found(text) }
    /// The settings were asked for in the menu bar. Whoever opens them puts it back.
    public var wantsSettings = false
    /// Shown once, also after a lock.
    public var notice: String?
    /// Why the vault itself, not the password, was refused at the last attempt.
    public private(set) var refused: Failure?
    /// Opened with the recovery code: the password may be forgotten.
    public private(set) var openedByCode = false
    /// The open vault has no recovery code: a forgotten password would lose everything.
    public private(set) var lacksCode = false
    /// Where a new recovery code was saved, until the owner has moved it off this Mac.
    public var savedCode: URL? {
        didSet { store?.set(savedCode?.path(percentEncoded: false), forKey: Self.savedKey) }
    }
    /// What would be left of a new code if the app ended now.
    @ObservationIgnored var unfinished: Unfinished? {
        didSet { store?.set(unfinished.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.unfinishedKey) }
    }
    /// The same from the last time, until the agent has said what became of it.
    @ObservationIgnored private var leftOver: Unfinished?
    /// For these two, which hold only a place and what a file must look like.
    private let store: UserDefaults?
    private static let savedKey = "recoveryCodeFile", unfinishedKey = "unfinishedRecoveryCode", strangersKey = "devicesByKey", orderKey = "itemOrder"
    /// The long job that has the whole window.
    public internal(set) var job: Job?
    /// Something typed in the editor is not saved. A lock drops it, and says so.
    public var hasUnsaved = false
    public var search = "" {
        didSet {
            guard search != oldValue else { return }
            copied = nil
            look()
            if !search.isEmpty { selection = shown.first?.id }
        }
    }
    public var selection: Data? {
        didSet {
            guard selection != oldValue else { return }
            hide()
            copied = nil
            asking.forget()
        }
    }
    /// What the owner asks for on the page of an item.
    @ObservationIgnored public private(set) lazy var asking = newAsking()
    /// For a sheet, which tells its own results.
    public func newAsking() -> Asking {
        let new = Asking { [weak self] in await self?.withdraw() }
        askings = askings.filter { $0.it != nil } + [Weak(it: new)]
        return new
    }
    private struct Weak<T: AnyObject> { weak var it: T? }
    @ObservationIgnored private var askings: [Weak<Asking>] = []
    /// A question of this window is on the screen, or about to be.
    var isAsked: Bool { askings.contains { $0.it?.waiting == true } }
    /// Also those of sheets, which hold what was typed just as well.
    @ObservationIgnored private var jobs: [Weak<Job>] = []
    func made(_ new: Job) { jobs = jobs.filter { $0.it != nil } + [Weak(it: new)] }
    var copied: Copied?

    public struct OneTimeCode: Equatable, Sendable {
        public let text: String
        public let until: Date
    }

    let now: @MainActor () -> Date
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
    /// How many changes of items are on their way, whose end is not known yet.
    private var saving = 0
    /// A rule is being taken away.
    public internal(set) var stopping = false
    /// One has just gone, and the next one has moved to where its button was.
    public internal(set) var settling = false
    /// Counts looks at the items, and tells which one is shown: two may be on their way at once.
    @ObservationIgnored private var refreshes = 0
    /// Goes up with each look at the vault.
    public private(set) var refreshed = 0
    /// Counts how often everything on the screen was hidden. What was asked for before that is not shown.
    private var covers = 0
    /// How long the last page of a job is there before its button works.
    @ObservationIgnored var readingTime = Duration.milliseconds(700)
    /// What the agent was last told about paper.
    private var writing = false
    private var telling: Task<Void, Never>?
    /// Why the way to the vault does not work, while `phase` is `unavailable`.
    public private(set) var trouble: Failure?
    /// Counts how often the agent went away.
    public private(set) var losses = 0
    /// Trying to reach it, before anything is said about it.
    public private(set) var reconnecting = false

    public init(_ transport: any VaultTransport, store: UserDefaults? = nil, now: @escaping @MainActor () -> Date = { Date() }) {
        (client, self.store, self.now) = (VaultClient(transport), store, now)
        findsLeaks = store?.bool(forKey: Self.leaksKey) ?? false
        order = store?.string(forKey: Self.orderKey).flatMap(Order.init) ?? .name
        savedCode = store?.string(forKey: Self.savedKey).map { URL(filePath: $0) }
        unfinished = store?.data(forKey: Self.unfinishedKey).flatMap { try? JSONDecoder().decode(Unfinished.self, from: $0) }
        leftOver = unfinished
        transport.onNews { [weak self] news in Task { @MainActor in await self?.hear(news) } }
    }

    // MARK: Opening and locking

    /// Shows what the agent has now. It may still be open from before this window was.
    public func start(because why: String = L("Gluon was locked")) async {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        forget(because: why)
        (refused, trouble) = (nil, nil)
        await closing?.value
        let before = locks
        do {
            let client = client
            let look = try await background { try client.look(again: true) }
            touchID = look.touchID
            await refreshRules()
            await refreshOwnPasskey()
            await refreshBackups()
            if let c = look.change { notice = Self.outcome(c.op, c.result) }
            await clearUp(look.change?.result)
            if let session = look.open {
                try await show(session, unless: before)
            } else {
                phase = switch look.situation {
                case .nothingYet: .new
                case .ready: .locked
                case .needsRescue, .trial, .newer: .needsRescue
                }
                refused = switch look.situation {
                case .trial: .trialFormat
                case .newer: .unsupportedFormat
                default: nil
                }
                if phase == .new { job = Job(.firstRun, self) }
            }
        } catch Failure.sessionExpired {
            phase = .locked // it was closed while we looked
        } catch {
            phase = .unavailable(Self.describe(error))
            trouble = error as? Failure ?? .badRequest
        }
    }

    /// The app ended while a new recovery code was outside. `result` is what the agent knows about it.
    private func clearUp(_ result: Result<Bool, any Error>?) async {
        guard let left = leftOver else { return }
        leftOver = nil
        if let op = left.asked.flatMap(Op.init(rawValue:)) {
            var refused = false
            if case .failure(let e)? = result { refused = !Self.isUnclear(op, e) }
            if result == nil { notice = Self.outcome(op, .failure(Failure.unreachable)) }
            guard refused else {
                savedCode = left.file?.place ?? savedCode // it may count
                return unfinished = nil
            }
        } else {
            let useless = Unfinished.useless(justNow: false, file: left.file != nil, paper: left.onPaper)
            notice = (notice.map { $0 + "\n" } ?? "") + sentences(L("Last time, Gluon ended before the new recovery code was registered."), useless)
        }
        if let file = left.file { _ = try? await background { file.discard() } }
        if unfinished == left { unfinished = nil }
    }

    /// What to ask before the app ends: a code is outside that does not open anything.
    public var lostByQuitting: String? { job.flatMap { $0.leavesCode && !$0.committing ? $0.ifStopped : nil } }
    public func quit() { job?.quit() }

    /// For the locked screen. Does not disturb a vault that was refused. If another program has opened the
    /// vault, the window shows that: it must not say locked, and the owner must be able to lock it here.
    public func refreshTouchID() async {
        await closing?.value
        let client = client
        let look = try? await background { try client.look(again: false) }
        touchID = look?.touchID ?? false
        await refreshRules()
        await refreshOwnPasskey()
        if look?.open != nil, phase == .locked, !working { await start(because: L("The vault was opened")) }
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
            } else if before != locks, error as? Failure != .sessionExpired {
                notice = Self.outcome(op, .failure(error)) // nobody is left to tell it on the page of the job
            }
            throw error
        }
        (phase, refused, examined) = (.locked, nil, false)
        do {
            guard before == locks else { throw Failure.sessionExpired }
            try await open { try $0.unlockNew(password) }
        } catch {
            notice = Self.outcome(op, .success(true))
            throw error
        }
    }

    public func unlock(_ credential: Credential) async throws {
        let opened = try await open { try $0.unlock(credential) }
        if opened, case .recoveryCode = credential, phase == .open { openedByCode = true }
    }
    public func unlockByTouch() async throws {
        try await open { try $0.unlockByTouch() }
    }

    /// macOS asks for the passkey first. Only its answer goes to the vault.
    public func unlockByPasskey() async throws {
        guard let passkeys, let domain = ownPasskey.domain, let ask = ownPasskey.asks else { throw Failure.passwordNeeded }
        let before = locks
        let secret = try await passkeys.answer(of: ask.passkey, for: domain, to: ask.salt)
        guard before == locks else { throw Failure.sessionExpired }
        try await open { try $0.unlockByPasskey(secret) }
    }

    /// Whether this is what opened it.
    @discardableResult private func open(_ work: @escaping @Sendable (VaultClient) throws -> VaultClient.Session) async throws -> Bool {
        // Another program may have opened the vault. Opening it again now would end what is about to be shown.
        if starting {
            while starting { try? await Task.sleep(for: .milliseconds(20)) }
            if phase == .open { return false }
        }
        let before = locks
        do {
            let session = try await run(work)
            try await show(session, unless: before)
            (refused, notice) = (nil, nil)
            return true
        } catch {
            // The vault may have opened although the window did not. Nothing else would close it.
            if error as? Failure != .busy {
                close()
                await closing?.value
            }
            if let f = error as? Failure, [.rollbackRejected, .integrityFailure, .anchorMissing, .unsupportedFormat, .trialFormat, .resourceLimit].contains(f) { refused = f }
            throw error
        }
    }

    private func show(_ session: VaultClient.Session, unless before: Int) async throws {
        let client = client
        let (items, spaces, state) = try await background { (try client.keptItems(session), try client.spaces(session), try client.state(session)) }
        guard before == locks, ended != session.number else { throw Failure.sessionExpired }
        (self.session, status, origin, lacksCode, self.items, self.spaces) = (session, state.status, state.origin, state.lacksCode, order.sorted(items), spaces)
        phase = .open
        Task {
            await refreshBackups()
            await refreshSync()
            await lookForSavedCode()
        }
        // It was opened some other way than by this job.
        if job?.committing != true { job = nil }
    }

    /// Whoever has deleted or moved it need not be reminded.
    private func lookForSavedCode() async {
        guard let file = savedCode else { return }
        let path = file.path(percentEncoded: false)
        let there = try? await background { FileManager.default.fileExists(atPath: path) }
        if there == false, savedCode == file { savedCode = nil }
    }

    /// What is on screen goes first; the agent may be in the middle of something long.
    public func lock() {
        forget()
        close()
    }
    /// Returns when the keys are gone.
    public func locked() async {
        lock()
        await closing?.value
    }

    private func forget(because why: String = L("Gluon was locked")) {
        if phase == .open, saving > 0 { notice = L("It is not certain that your changes were saved. Open the vault and check") } else if phase == .open, hasUnsaved { notice = L("What you were editing was not saved") }
        if let job { notice = job.whatIsLeft(because: why) ?? notice }
        for j in jobs { j.it?.drop() }
        (job, writing) = (nil, false)
        locks += 1
        (session, items, activity, search, selection, examined, sync, sharing) = (nil, [], [], "", nil, false, nil, Sharing())
        (filter, reviews, leaked, quiet, spaces) = (.all, [:], [], [], [Space()])
        (openedByCode, lacksCode, hasUnsaved, copied) = (false, false, false, nil)
        asking.forget()
        quick.forget()
        hide()
        if phase == .open { phase = .locked }
        if phase == .new { job = Job(.firstRun, self) }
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
            forget(because: L("The connection to Gluon’s background helper was lost"))
            phase = .unavailable(L("The connection to Gluon’s background helper was lost. The vault is locked"))
            trouble = .unreachable
            losses += 1
        case .settings:
            wantsSettings = true
        case .quick:
            showQuick()
        case .ended(let session):
            ended = session
            if session == self.session?.number || examined && self.session == nil { forget() }
        case .opened:
            // What the window is doing may end with the vault open or locked, so look only after it.
            while working || starting { try? await Task.sleep(for: .milliseconds(100)) }
            if phase == .locked { await refreshTouchID() }
        case .changed:
            while working || starting { try? await Task.sleep(for: .milliseconds(100)) }
            // Quietly: the owner did not ask for it, so nothing of the owner's may be turned away meanwhile.
            if phase == .open { try? await refresh(quietly: true) }
            await refreshBackups()
            await refreshSync()
        }
    }

    // MARK: Items

    public var selected: Item? { items.first { $0.id == selection } }

    public func reveal(_ part: SecretPart) async throws {
        guard let item = selected else { return }
        let before = covers
        let text = try await secret(item, part)
        if selection == item.id, before == covers { revealed[part] = text }
    }
    public func hide(_ part: SecretPart) { revealed[part] = nil }

    /// Nothing secret is left on the screen.
    public func hide() {
        covers += 1
        (revealed, code) = ([:], nil)
    }
    public func hideCode() { code = nil }

    public func revealCode() async throws {
        guard let item = selected, item.hasCode else { return }
        let before = covers
        let c = try await run(quietly: true) { try $0.oneTimeCode($1, item.id) }
        guard selection == item.id, before == covers else { return }
        // The agent takes the code when the owner says yes, not when it was asked.
        let new = OneTimeCode(text: c.code, until: now().addingTimeInterval(Double(c.secondsLeft)))
        code = new
        // It is shown once. The next one is another question.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(c.secondsLeft))
            if self?.code == new { self?.code = nil }
        }
    }

    public func copy(_ part: SecretPart) async throws { if let item = selected { try await copy(part, of: item) } }
    func copy(_ part: SecretPart, of item: Item) async throws {
        try await run(quietly: true) { try $0.copy($1, item.id, part) }
    }
    /// Returns for how many seconds the code is still good.
    @discardableResult public func copyCode() async throws -> Int? {
        guard let item = selected else { return nil }
        return try await copyCode(of: item)
    }
    func copyCode(of item: Item) async throws -> Int {
        try await run(quietly: true) { try $0.copyCode($1, item.id) }
    }
    func searched() async throws -> SearchedPage? { try await run(quietly: true) { try $0.searched($1) } }
    func fillSearched(_ item: Item) async throws { try await run(quietly: true) { try $0.fillSearched($1, item.id) } }
    func endSearch() {
        let client = client
        Task { try? await background { try client.endSearch() } }
    }
    /// Takes back whatever the agent asks the owner for this window.
    private func withdraw() async {
        let client = client
        try? await background { try client.withdraw() }
    }

    public func notes(of item: Item) async throws -> String {
        item.hasNotes ? try await secret(item, .notes) : ""
    }
    private func secret(_ item: Item, _ part: SecretPart) async throws -> String {
        try await run(quietly: true) { try $0.reveal($1, item.id, part) }
    }

    public func add(_ kind: Kind, _ patch: Patch, request: UUID) async throws {
        saving += 1
        defer { saving -= 1 }
        let id = try await run { try $0.add($1, request: request, kind, patch) }
        try await refresh()
        // It was added while only this vault was in view, so it belongs there.
        if case .space(let s) = filter, let new = items.first(where: { $0.id == id }), new.shelf.space != s.id {
            var shelf = new.shelf
            shelf.space = s.id
            try? await arrange(new, shelf)
        }
        show(id)
    }
    public func edit(_ item: Item, _ patch: Patch) async throws {
        guard patch != Patch() else { return }
        saving += 1
        defer { saving -= 1 }
        try await run { try $0.edit($1, item, patch) }
        hide()
        try await refresh()
    }
    public func delete(_ item: Item) async throws {
        let at = shown.firstIndex { $0.id == item.id }
        try await run { try $0.delete($1, item) }
        try await refresh()
        goOn(from: item, at)
    }
    /// To the one that is now where it was.
    private func goOn(from item: Item, _ at: Int?) {
        guard selection == item.id else { return } // the owner has gone on to another one
        let left = shown
        selection = at.flatMap { left.isEmpty ? nil : left[min($0, left.count - 1)].id }
    }
    /// Something new, wherever the list was.
    private func show(_ new: Data) {
        search = ""
        if !shown.contains(where: { $0.id == new }) { filter = .all }
        selection = new
    }
    /// The rules of the item stay. `forgetting` deletes its earlier passwords, which the agent asks about.
    public func arrange(_ item: Item, _ shelf: Shelf, forgetting: Bool = false) async throws {
        let at = shown.firstIndex { $0.id == item.id }
        saving += 1
        defer { saving -= 1 }
        try await run { try $0.arrange($1, item, shelf, forgetting: forgetting) }
        if forgetting { hide() }
        try await refresh()
        if !shown.contains(where: { $0.id == item.id }) { goOn(from: item, at) }
    }
    func emptyTrash() async throws {
        saving += 1
        defer { saving -= 1 }
        _ = try await run { try $0.emptyTrash($1) }
        try await refresh()
        if !shown.contains(where: { $0.id == selection }) { selection = nil }
    }
    public func files(_ item: Item) async throws -> [ItemFile] { try await run(quietly: true) { try $0.files($1, of: item.id) } }
    func addFile(_ item: Item, _ file: URL) async throws {
        saving += 1
        defer { saving -= 1 }
        try await run { try $0.addFile($1, item, file, name: file.lastPathComponent, request: UUID()) }
        try await refresh()
    }
    func saveFile(_ item: Item, _ file: ItemFile, to place: URL) async throws { try await run { try $0.saveFile($1, item, file, to: place) } }
    func removeFile(_ item: Item, _ file: ItemFile) async throws {
        saving += 1
        defer { saving -= 1 }
        try await run { try $0.removeFile($1, item, file) }
        try await refresh()
    }
    func duplicate(_ item: Item, title: String) async throws {
        saving += 1
        defer { saving -= 1 }
        let id = try await run { try $0.duplicate($1, item, title: title) }
        try await refresh()
        show(id)
    }

    func name(_ space: Space?, _ name: String) async throws -> String {
        saving += 1
        defer { saving -= 1 }
        let id = try await run { try $0.name($1, space?.id, name) }
        try await refresh()
        return id
    }
    func drop(_ space: Space, trash: Bool) async throws {
        saving += 1
        defer { saving -= 1 }
        try await run { _ = try $0.drop($1, space.id, trash: trash) }
        try await refresh()
    }

    // MARK: Passwords that were made

    /// Nothing is said if it fails: the password is still where it was made.
    public func keepMade(_ password: String, site: String) async {
        _ = try? await run(quietly: true) { try $0.keepMade($1, password, site: site) }
    }
    public func made() async throws -> [Made] { try await run(quietly: true) { try $0.made($1) } }
    public func reveal(_ m: Made) async throws -> String { try await run(quietly: true) { try $0.reveal($1, m.id, .secret) } }
    public func copy(_ m: Made) async throws { try await run(quietly: true) { try $0.copy($1, m.id, .secret) } }

    public func refreshQuiet() async {
        guard phase == .open, let now = try? await run(quietly: true, { try $0.quietSpaces($1) }), phase == .open else { return }
        quiet = now
    }
    func keepQuiet(_ space: String, _ on: Bool) async throws { try await run(quietly: true) { try $0.setQuiet($1, space, on) } }
    /// Takes the vault a while when there are many, so the window asks for it after the items are there.
    public func refreshReviews() async {
        await refreshQuiet()
        guard phase == .open, let new = try? await run(quietly: true, { try $0.review($1) }), phase == .open else { return }
        reviews = new
        merge()
        // Only advice. Without a connection it comes the next time.
        if findsLeaks { _ = try? await findLeaks() }
    }
    /// Returns how many there are.
    @discardableResult public func findLeaks() async throws -> Int {
        guard findsLeaks else { return 0 }
        let found = Set(try await run(quietly: true) { try $0.leaks($1) })
        guard phase == .open, findsLeaks else { return 0 }
        leaked = found
        for id in reviews.keys { reviews[id]?.isLeaked = false }
        merge()
        return found.count
    }
    private func merge() { for id in leaked { reviews[id, default: Review()].isLeaked = true } }

    // MARK: Signing for git

    public func makeSSHKey(title: String) async throws {
        saving += 1
        defer { saving -= 1 }
        let id = try await run { try $0.makeSSHKey($1, title: title) }
        try await refresh()
        show(id)
    }
    /// A new rule, or a changed one of the item's. The agent asks the owner with all of it.
    public func allow(_ rule: Rule, for item: Item) async throws {
        saving += 1
        defer { saving -= 1 }
        try await run { try $0.allow($1, item, rule) }
        try await refresh()
    }
    public func remove(_ rule: Rule, from item: Item) async throws {
        saving += 1
        defer { saving -= 1 }
        try await run { try $0.remove($1, item, rule) }
        try await refresh()
    }
    public func refreshActivity() async throws { activity = try await run(quietly: true) { try $0.activity($1) } }

    /// What macOS may suggest.
    package func suggestions() async throws -> [Suggestion] { try await run(quietly: true) { try $0.suggestions($1) } }

    /// Also the status: a change may be saved although the independent note is behind.
    private func refresh(quietly: Bool = false) async throws {
        refreshes += 1
        let mine = refreshes
        let (items, spaces, state) = try await run(quietly: quietly) { (try $0.keptItems($1), try $0.spaces($1), try $0.state($1)) }
        guard mine > refreshed else { return } // a later one was faster
        refreshed = mine
        self.spaces = spaces
        // It may have got another name.
        if case .space(let s) = filter, spaces.count == 1 || !spaces.contains(s) { filter = spaces.count == 1 ? .all : spaces.first { $0.id == s.id }.map(Filter.space) ?? .all }
        (self.items, status, origin, lacksCode) = (order.sorted(items), state.status, state.origin, state.lacksCode)
    }

    // MARK: Long jobs

    /// Takes the whole window. Another one goes on, unless it has not begun or is done.
    public func begin(_ kind: Job.Kind) { take(Job(kind, self)) }
    func take(_ new: Job) {
        guard job?.canGiveWay != false else { return }
        hide()
        asking.forget()
        job = new
        paper(new.holdsNew)
    }

    /// Restoring needs a locked vault.
    public func lockToRestore() {
        lock()
        begin(.restore)
    }

    /// The owner is done with it, or gives it up. Nothing it held may stay.
    func end(_ old: Job) {
        guard job === old else { return }
        job = nil
        if examined { return lock() } // the agent holds something for it too
        paper(false)
        if phase == .new { job = Job(.firstRun, self) }
    }

    /// The agent is not there yet and was never seen, so nothing can have been made.
    public func follow(_ setup: AgentSetup) async {
        switch setup.step {
        case .ready:
            // A window that comes back finds everything as it was.
            switch phase {
            case .starting, .unavailable: await start()
            case .new, .locked, .open, .needsRescue: break
            }
        // macOS allows it on its own nearly always, and shows a note about it. A page of ours would only ask twice.
        case .explain: if !setup.worked { await Task { await setup.begin() }.value } // goes on when the window changes with it
        case .approval, .misplaced: if !setup.worked, job == nil { job = Job(.firstRun, self) }
        case .trouble: if phase != .open { job = nil }
        case .looking, .refusedByMac: break
        }
    }

    /// Quietly at first: macOS starts the agent again by itself. `again` is the owner's button, which also
    /// replaces an agent that still does not answer.
    public func reconnect(_ setup: AgentSetup, again: Bool = false) async {
        guard !reconnecting else { return }
        reconnecting = true
        defer { reconnecting = false }
        let wasReady = setup.step == .ready
        await setup.reach()
        if again, case .trouble = setup.step { await setup.registerAgain() }
        if setup.step == .ready, wasReady { await start() } // otherwise `follow` does
    }

    /// Nothing can be lost by locking before there is a vault, except a password that is being made up.
    public var canLock: Bool { phase != .new || examined || job?.committing == true }

    /// Nobody looks at the window any more, so it shows nothing secret when it comes back. What is still on
    /// its way is taken back.
    public func windowClosed() {
        asking.forget()
        hide()
        job?.putAway()
    }

    func paper(_ on: Bool) {
        guard on != writing else { return }
        writing = on
        let (client, before) = (client, telling)
        telling = Task {
            await before?.value
            try? await background { try client.paper(on) }
        }
    }

    // MARK: Settings

    public func refreshRules() async {
        let client = client
        guard let r = try? await background({ try client.rules() }) else { return }
        (rules, hasTouch) = r
    }
    /// The agent asks first if this locks later or opens more easily. Whatever comes of it, what is shown
    /// afterwards is what the agent does.
    public func setRules(_ new: Rules) async throws {
        let client = client
        defer { Task { await refreshRules() } }
        try await background { try client.setRules(new) }
        rules = new
    }
    public func refreshBackups() async {
        let client = client
        if let b = try? await background({ try client.backups() }) { backups = b }
    }
    /// Nil for the usual folder. Also tries again if the last backup failed.
    public func setBackupFolder(_ f: URL?) async throws {
        let client = client
        try await background { try client.setBackupFolder(f) }
        await refreshBackups()
    }
    public func refreshOwnPasskey() async {
        let client = client
        if let p = try? await background({ try client.ownPasskey() }) { ownPasskey = p }
    }
    /// The password first: this adds a way in. Then macOS asks where to keep the new passkey, and uses it once, so that
    /// what is kept is known to work.
    public func addOwnPasskey(password: String) async throws {
        guard let passkeys, let domain = ownPasskey.domain else { throw Failure.notAllowed }
        let salt = try await run { try $0.newOwnPasskey($1, password: password) }
        let passkey = try await passkeys.make(for: domain)
        let secret = try await passkeys.answer(of: passkey, for: domain, to: salt)
        guard !Task.isCancelled else { throw Failure.notConfirmed }
        try await run { try $0.keepOwnPasskey($1, passkey, secret: secret) }
        await refreshOwnPasskey()
    }
    public func removeOwnPasskey() async throws {
        let client = client
        try await background { try client.removeOwnPasskey() }
        await refreshOwnPasskey()
    }
    public func refreshPhone() async {
        let client = client
        if let p = try? await background({ try client.phone() }) { phone = p }
    }
    public func startPairing() async throws -> String {
        let client = client
        return try await background { try client.startPairing() }
    }
    /// Whether a phone has read the code already.
    public func phoneIsThere() async -> Bool {
        let client = client
        return (try? await background { try client.phoneIsThere() }) == true
    }
    /// Returns once the phone has answered and the owner has said yes on this Mac.
    public func finishPairing() async throws {
        let client = client
        try await background { try client.finishPairing() }
        await refreshPhone()
    }
    public func removePhone() async throws {
        let client = client
        try await background { try client.removePhone() }
        await refreshPhone()
    }

    // MARK: Other devices

    public func refreshSync() async {
        guard phase == .open else { return (sync, sharing) = (nil, Sharing()) }
        guard let s = try? await run(quietly: true, { try $0.sync($1) }) else { return }
        // Not each time anew, or every page would be drawn again.
        if sync != s { sync = s }
        if s.situation == .on { tellOfDevices(s) }
        let all = s.situation == .on ? try? await run(quietly: true, { try $0.sharing($1) }) : Sharing()
        if phase == .open, let all, sharing != all { sharing = all }
    }
    public func startSync() async throws { try await changingSync { try $0.startSync($1) } }
    public func stopSync() async throws { try await changingSync { try $0.stopSync($1) } }
    public func removeDevice(_ d: SyncState.Device) async throws { try await changingSync { try $0.removeDevice($1, d.id) } }
    public func trustDevices() async throws { try await changingSync { try $0.trustDevices($1) } }
    /// What the new device has to read from this screen.
    public func invite() async throws -> String { try await run(quietly: true) { try $0.invite($1) } }
    /// What a phone needs besides, to tell whether the same password is typed there.
    public func passwordHint() async throws -> Data? { try await run(quietly: true) { try $0.passwordHint($1) } }
    /// Waits for the new device. Returns the digits to compare.
    public func meet() async throws -> String { try await run(quietly: true) { try $0.meet($1) } }
    public func admit() async throws { try await changingSync { try $0.admit($1) } }
    /// On the new device: waits for the other one, and returns the digits to compare.
    public func join(code: String) async throws -> String { try await run(quietly: true) { try $0.join($1, code: code) } }
    public func confirmJoin() async throws { try await changingSync { try $0.confirmJoin($1) } }
    /// No other device was asked about these, so the owner has to hear of each. Once, also when it came while Gluon
    /// was closed. Those that were there before this Mac was are no news.
    private func tellOfDevices(_ s: SyncState) {
        guard let store, phase == .open else { return }
        let all = s.devices.filter { $0.byKey && !$0.isThis }, known = store.stringArray(forKey: Self.strangersKey), new = all.filter { !(known ?? []).contains($0.number) }
        if known == nil || !new.isEmpty { store.set((known ?? []) + new.map(\.number), forKey: Self.strangersKey) }
        guard known != nil, !new.isEmpty else { return }
        notice = sentences(L("A new device came in with your Secret Key: \(new.map(\.number).listed)."), L("If that was not you, remove it in the settings under “Devices”, change your master password, and make a new Secret Key."))
    }

    /// Makes a Secret Key and keeps it in a file for the owner. It counts only if it can be read there again. An
    /// earlier one stops working.
    public func makeKey(
        password: String, at place: URL, draw: @escaping @Sendable (String) -> Data?, read: @escaping @Sendable (Data) -> String?,
        isShared: (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) }
    ) async throws {
        guard !isShared(place.deletingLastPathComponent()) else { throw KeyTrouble.shared }
        let code = try await run(quietly: true) { try $0.newKey($1) }
        let (file, kept) = try await background {
            guard let page = draw(code) else { throw Failure.storage }
            let file = CodeFile(page, at: place)
            return (file, try file.write(page, with: code, read: read))
        }
        do { try await changingSync { try $0.makeKey($1, kept, password: password) } } catch {
            // Nobody knows whether it counts if no answer came.
            if ![.unreachable, .indeterminate].contains(error as? Failure) { try? await background { file.discard() } }
            throw error
        }
    }
    public enum KeyTrouble: Error { case shared }
    public func showKey() async throws -> String { try await run(quietly: true) { try $0.showKey($1) } }
    /// On the new device, without any other. Returns when it is in.
    public func enter(key: String, password: String) async throws { try await changingSync { try $0.enter($1, key: key, password: password) } }
    /// Nobody wants to add a device any more.
    public func part() async {
        let client = client
        try? await background { try client.part() }
    }
    public func choices(_ item: Data) async throws -> [SyncChoice] { try await run(quietly: true) { try $0.choices($1, item) } }
    public func choose(_ item: Data, _ wanted: SyncChoice?, seen: [SyncChoice]) async throws { try await changingSync { try $0.choose($1, item, wanted, seen: seen) } }


    // MARK: Other people

    /// What the other person has to read. The digits to compare come from the two after it, and `part` ends all.
    public func invitePerson() async throws -> String { try await run(quietly: true) { try $0.invitePerson($1) } }
    public func meetPerson() async throws -> String { try await run(quietly: true) { try $0.meetPerson($1) } }
    public func joinPerson(code: String) async throws -> String { try await run(quietly: true) { try $0.joinPerson($1, code: code) } }
    public func keepPerson(name: String) async throws { try await changingSync { try $0.keepPerson($1, name: name) } }
    public func forget(_ p: Sharing.Person) async throws { try await changingSync { try $0.forget($1, p.id) } }
    public func share(_ item: Data, with person: Data, _ role: Sharing.Role, programs: Bool = false) async throws {
        try await changingSync { try $0.share($1, item, with: person, role, programs: programs) }
    }
    public func share(_ items: [Data], with person: Data, _ role: Sharing.Role, programs: Bool = false) async throws {
        try await changingSync { try $0.share($1, items, with: person, role, programs: programs) }
    }
    public func follow(_ item: Data) async throws { try await changingSync { try $0.follow($1, item) } }

    private func changingSync(_ work: @escaping @Sendable (VaultClient, VaultClient.Session) throws -> Void) async throws {
        defer { Task { await refreshSync() } }
        try await run(quietly: true, work)
    }

    /// Whether the setting has a meaning on this Mac.
    public var canUseTouch: Bool { hasTouch }

    // MARK: Looking after the vault

    /// Six words, to be joined by "-".
    public func suggestWords() async throws -> [String] { try await run { try $0.suggestWords() } }
    public func strength(_ password: String) async throws -> Strength { try await run(quietly: true) { try $0.strength(password) } }

    public func prepareRecovery(_ c: Credential) async throws -> String { try await run { try $0.prepareRecovery($1, c) } }
    public func confirmRecovery(kept: String) async throws {
        try await changeKeys(.confirmRecovery) { try $0.confirmRecovery($1, kept: kept) }
    }

    public func prepareRotation(_ c: Credential) async throws -> String { try await run { try $0.prepareRotation($1, c) } }
    public func rotate(kept: String, newPassword: String) async throws {
        try await changeKeys(.rotate) { try $0.rotate($1, kept: kept, newPassword: newPassword) }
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
    static func isUnclear(_ op: Op, _ error: any Error) -> Bool {
        switch error as? Failure {
        case nil, .indeterminate, .unreachable: true
        // The vault keeps its old keys then, but a new vault may already have its name.
        case .checkpointUnavailable: op != .rotate && op != .confirmRecovery
        default: false
        }
    }

    /// Tells the owner which password and which recovery code count now.
    static func outcome(_ op: Op, _ result: Result<Bool, any Error>) -> String {
        switch (op, result) {
        case (.rotate, .success(true)):
            L("The keys were replaced. Open the vault with your new password. Backups that you made yourself still have the old password. Make a new backup and check that it opens with the new password. Only then throw away the old backups and the old recovery code. Automatic backups with the old password are deleted once a new one has been checked. Those on a disk that is not connected stay until you connect it.")
        case (.rotate, .success(false)):
            L("The keys were replaced, but the last step remains. It continues when you open the vault with your new password.")
        case (.rotate, .failure(let e)) where isUnclear(op, e):
            L("It is not certain that the keys were replaced. If the new password does not open the vault, try the old one. Do not throw away either recovery code, old or new.")
        case (.rotate, .failure(let e)) where e as? Failure == .passwordReused:
            L("This was the password you already had, so the keys were not replaced. Your current password and recovery code still work. The new recovery code from a moment ago does not work. If you still have it, throw it away.")
        case (.rotate, .failure):
            L("The keys were not replaced. Your current password and recovery code still work. The new recovery code from a moment ago does not work. If you still have it, throw it away.")
        case (.confirmRecovery, .success):
            L("The new recovery code is registered. The old code no longer opens this vault. Keep the file or the paper with the new code. Backups made earlier, automatic ones too, still open with the old code. If somebody may have seen the old code, replace your password and keys.")
        case (.confirmRecovery, .failure(let e)) where isUnclear(op, e):
            L("It is not certain that the new recovery code was registered. Do not throw away either code, old or new. When you need one, try the new code first.")
        case (.confirmRecovery, .failure(let e)):
            L("The new recovery code was not registered. If you have an earlier code, it still works.\nReason: \(describe(e))")
        case (_, .success):
            L("The new vault is ready. Open it with your new password.")
        case (_, .failure(let e)) where isUnclear(op, e):
            L("It is not certain that the new vault is in place. If the new password does not open it, try the old one. Do not throw away either of them.")
        case (_, .failure(let e)):
            L("The new vault was not made.\nReason: \(describe(e))")
        }
    }

    public func cancelRotation() async throws {
        try await run { try $0.cancelRotation($1) }
        try await refresh()
    }

    public func backup(to file: URL, _ c: Credential) async throws -> Report { try await run { try $0.backup($1, to: file, c) } }
    public func verifyBackup(_ file: FileHandle, _ c: Credential) async throws -> Report { try await run { try $0.verifyBackup(file, c) } }
    /// The first step of a restore. What opens the file is kept until the last one, so leaving the Mac now
    /// matters as much as when open.
    public func checkBackup(_ file: FileHandle, _ c: Credential) async throws -> Report {
        let before = locks
        let report = try await verifyBackup(file, c)
        guard before == locks else { throw Failure.sessionExpired }
        if phase != .open { examined = true }
        return report
    }
    public func restore(_ file: FileHandle, _ c: Credential, newPassword: String, settingAside: Bool = false) async throws {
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
    public func commitImport(request: UUID, _ chosen: Set<Int>) async throws {
        try await run { try $0.commitImport($1, request: request, chosen) }
        do { try await refresh() } catch Failure.sessionExpired { throw Failure.sessionExpired } catch { throw Failure.indeterminate } // they are in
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

/// macOS's own window for passkeys. `notConfirmed` if the owner closes it.
@MainActor public protocol PasskeySheet {
    /// Returns what names the new one.
    func make(for domain: String) async throws -> Data
    /// 32 bytes that only this passkey can make of the salt, and always the same ones.
    func answer(of passkey: Data, for domain: String, to salt: Data) async throws -> Data
}

/// The vault blocks its thread, so it does not get one that Swift's tasks share.
package func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result(catching: work)) }
    }
}
