import Foundation
import GluonCore
import Observation
import UIKit
import UniformTypeIdentifiers

/// The vault on this phone, for the screens. Open only while the app is on the screen.
@MainActor @Observable final class VaultModel {
    enum Step: Equatable { case looking, empty, locked, open, stuck(String) }
    /// A backup that the owner chose, copied here because the place it came from may go away.
    struct Backup: Identifiable, Equatable { let file: URL; var id: URL { file } }
    struct Code: Equatable { let text: String; let until: Date }

    static let idle: TimeInterval = 10 * 60
    static let backupType = UTType(importedAs: "com.quantum-box.gluon.backup")

    private(set) var step = Step.looking
    private(set) var items: [Item] = []
    /// Goes up with each look at the vault.
    private(set) var taken = 0
    /// Which of them the list shows.
    var filter = Filter.all
    /// The vaults that the items are sorted into.
    private(set) var spaces = [Space()]
    /// How the list is sorted. Kept for the next time.
    var order = UserDefaults.standard.string(forKey: VaultModel.orderKey).flatMap(Order.init) ?? .name {
        didSet {
            UserDefaults.standard.set(order.rawValue, forKey: Self.orderKey)
            items = order.sorted(items)
        }
    }
    private static let orderKey = "itemOrder"
    /// The passwords that could be better. Worked out by the vault after each opening and change.
    private(set) var reviews: [Data: Review] = [:]
    /// Whether Gluon may ask on the internet about leaks. Off until the owner says so.
    var findsLeaks = UserDefaults.standard.bool(forKey: VaultModel.leaksKey) {
        didSet {
            UserDefaults.standard.set(findsLeaks, forKey: Self.leaksKey)
            if !findsLeaks { UserDefaults.standard.removeObject(forKey: Self.leaksKnownKey) }
            take(items, spaces)
        }
    }
    /// How long an open vault may be left alone. Never longer than `idle`, which is also what a new phone has.
    var idleMinutes = VaultModel.choice(VaultModel.idleKey, VaultModel.idleChoices, 10) { didSet { UserDefaults.standard.set(idleMinutes, forKey: Self.idleKey) } }
    /// For how many seconds something that was copied stays.
    var clearsAfter = VaultModel.choice(VaultModel.clearKey, VaultModel.clearChoices, 60) { didSet { UserDefaults.standard.set(clearsAfter, forKey: Self.clearKey) } }
    static let idleChoices = [1, 2, 5, 10], clearChoices = [30, 60, 90]
    private static let idleKey = "idleMinutes", clearKey = "clearsAfter", namesKey = "suggestNames"
    private static func choice(_ key: String, _ all: [Int], _ usual: Int) -> Int {
        let kept = UserDefaults.standard.integer(forKey: key)
        return all.contains(kept) ? kept : usual
    }
    /// Whether iOS may know sites and user names, to show them above the keyboard. As on the Mac, on until the owner turns it off.
    var suggestsNames = UserDefaults.standard.object(forKey: VaultModel.namesKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(suggestsNames, forKey: Self.namesKey)
            renewNames()
        }
    }
    @ObservationIgnored private let names: any NameStore
    @ObservationIgnored private(set) var naming: Task<Void, Never>?
    private static let leaksKey = "findsLeaks", leaksKnownKey = "leaksKnown"
    @ObservationIgnored private let leaks: Leaks
    private(set) var hasLatch = false
    private(set) var working = false
    private(set) var problem: String?
    /// Said for a moment at the bottom of the screen.
    private(set) var note: String?
    var backup: Backup?
    /// An item that the owner is adding or changing.
    private(set) var editing: Editing?

    @ObservationIgnored private let home: Home?
    @ObservationIgnored private let vault: PhoneVault?
    @ObservationIgnored private var used = Date()
    /// Counts openings and closings. What was asked for before the last one no longer matters.
    @ObservationIgnored private var turn = 0
    /// The owner said no to the face or the finger, so it is not asked again without a tap.
    @ObservationIgnored private var declined = false
    /// Waited for before the next opening. Else it could come after it, and close what was just opened.
    @ObservationIgnored private(set) var closing: Task<Void, Never>?

    /// Nil if this build knows no sync server.
    let sync: PhoneSync?

    init(_ home: Home? = .shared, sync: PhoneSync? = .built(), leaks: (any LeakAsking)? = nil, names: any NameStore = PhoneNames()) {
        self.names = names
        // An app on a phone does not stay, so what is known is written down. Else every start would ask again about all.
        self.leaks = Leaks(leaks ?? PwnedPasswords(), stored: UserDefaults.standard.data(forKey: Self.leaksKnownKey)) { UserDefaults.standard.set($0, forKey: Self.leaksKnownKey) }
        (self.home, vault, self.sync) = (home, home.map(PhoneVault.init), sync)
        sync?.arrived = { [weak self] in await self?.reload() }
        sync?.prove = { [weak self] in try await self?.prove($0) ?? { throw Failure.sessionExpired }() }
    }

    // MARK: Opening and closing

    /// The app came to the screen.
    func appear() async {
        guard step != .open, !working else { return }
        await look()
        if step == .locked, hasLatch, !declined, backup == nil { await unlockByFace() }
    }

    private func look() async {
        guard let vault, let home else { return step = .stuck(String(localized: "This app was signed without the rights it needs to keep a vault.")) }
        turn += 1
        let mine = turn
        await closing?.value
        guard mine == turn else { return } // else it would stay open behind the owner's back
        do {
            let s = try await vault.look()
            guard mine == turn else { return }
            hasLatch = Latch.load(home) != nil
            step = switch s {
            case .nothingYet: .empty
            case .ready: .locked
            case .newer: .stuck(said(Failure.unsupportedFormat))
            case .needsRescue, .trial: .stuck(said(Failure.integrityFailure))
            }
            if step == .empty { renewNames() }
        } catch {
            if mine == turn { step = .stuck(said(error)) }
        }
    }

    func unlock(password: String) async {
        guard let vault, let home, step == .locked else { return }
        await work { [self] mine in
            let kept = try await vault.unlock(password: password)
            // Without a face or a finger on this phone there is simply the password each time.
            do { try Latch(kept).save(home) } catch { Latch.remove(home) }
            try await opened(mine)
        }
    }

    func unlockByFace() async {
        guard let vault, let home, step == .locked, let latch = Latch.load(home) else { return hasLatch = false }
        await work { [self] mine in
            do {
                let kept = try await latch.open(String(localized: "Open your vault"))
                guard mine == turn else { return }
                do { try await vault.unlock(kept) } catch Failure.unlockFailed { throw Latch.Shut.over }
                try await opened(mine)
            } catch Latch.Shut.cancelled {
                declined = true
            } catch Latch.Shut.over {
                Latch.remove(home)
                hasLatch = false
                problem = String(localized: "Enter your password once. After that, Face ID or Touch ID works again.")
            } catch Latch.Shut.failed {
                (declined, problem) = (true, said(Latch.Shut.failed))
                latch.countFailure(home)
            }
        }
    }

    /// That it is still the owner, while the vault is open. The passcode does not count, as when it is opened.
    private func prove(_ reason: String) async throws {
        touched()
        guard let home, step == .open else { throw Failure.sessionExpired }
        guard let latch = Latch.load(home) else { throw Latch.Shut.over }
        do { _ = try await latch.open(reason) } catch Latch.Shut.over {
            Latch.remove(home)
            throw Latch.Shut.over
        } catch Latch.Shut.failed {
            latch.countFailure(home)
            throw Latch.Shut.failed
        }
        touched()
    }

    private func opened(_ mine: Int) async throws {
        guard let vault else { return }
        let (all, spaces, session) = (try await vault.items(), try await vault.spaces(), await vault.current)
        // It was locked in between.
        guard mine == turn else { return await vault.close() }
        if let left = editing?.left, Date().timeIntervalSince(left) > Self.idle { editing = nil }
        editing?.left = nil
        take(all, spaces)
        (step, used, declined) = (.open, Date(), false)
        sync?.begin(vault, session)
    }
    private func take(_ all: [Item], _ spaces: [Space]) {
        self.spaces = spaces
        items = order.sorted(all)
        taken += 1
        renewNames()
        if case .tag(let t) = filter, !all.tags.contains(t) { filter = .all }
        // It may have got another name.
        if case .space(let s) = filter, spaces.count == 1 || !spaces.contains(s) { filter = spaces.count == 1 ? .all : spaces.first { $0.id == s.id }.map(Filter.space) ?? .all }
        let mine = turn
        Task {
            if let vault, let new = try? await vault.review(), mine == turn {
                reviews = new
                await findLeaks(mine)
            }
            // What was put there so long ago that nobody will want it back.
            let end = Date().addingTimeInterval(-Double(Shelf.daysInTrash) * 86400)
            if canEdit, mine == turn, items.contains(where: { $0.shelf.trashed.map { $0 < end } == true }), let vault {
                if (try? await vault.emptyTrash(before: end)) != nil { await changed() }
            }
        }
    }
    /// Makes what iOS knows the same as what is in the vault, all of it anew, so that nothing that is gone can stay. One after
    /// the other, and each looks at how things are when its turn comes. While the vault is locked it can only be emptied.
    func renewNames() {
        let (mine, before) = (turn, naming)
        naming = Task { [names] in
            await before?.value
            guard await names.isEnabled() else { return }
            if !suggestsNames || step == .empty {
                try? await names.removeAll()
                return
            }
            guard mine == turn, step == .open, let vault, let all = try? await vault.suggestions(), mine == turn, suggestsNames else { return }
            try? await names.replace(with: all)
        }
    }
    /// Only advice. Without a connection it comes the next time.
    private func findLeaks(_ mine: Int) async {
        guard findsLeaks, let vault else { return }
        let session = await vault.current
        guard let found = try? await leaks.find({ op, values in try await vault.pass(session, op, values) }), mine == turn, findsLeaks else { return }
        for id in found { reviews[id, default: Review()].isLeaked = true }
    }
    /// Another device has changed something.
    private func reload() async {
        guard let vault, step == .open else { return }
        let mine = turn
        if let all = try? await vault.items(), let spaces = try? await vault.spaces(), mine == turn, step == .open { take(all, spaces) }
    }

    /// At once on the screen. The file is let go of right after, before iOS puts the app to sleep.
    func lock() {
        guard let vault else { return }
        turn += 1
        sync?.stop()
        (items, reviews, note) = ([], [:], nil)
        Self.dropOpened()
        if editing?.left == nil { editing?.left = Date() }
        if step == .open || step == .locked { step = .looking }
        let app = UIApplication.shared
        let time = app.beginBackgroundTask()
        closing = Task { [closing] in
            await closing?.value
            await vault.close()
            app.endBackgroundTask(time)
        }
    }
    /// The button, and nobody was there for a while.
    func lockHere() async {
        lock()
        (declined, editing) = (true, nil)
        await look()
    }
    func watch() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            if step == .open, Date().timeIntervalSince(used) > Double(idleMinutes) * 60 { await lockHere() }
            if let left = editing?.left, Date().timeIntervalSince(left) > Self.idle { editing = nil }
            sync?.tend()
        }
    }
    func touched() { used = Date() }

    // MARK: From the Mac

    /// Whatever the owner picked in Files, or sent here by AirDrop.
    func choose(_ file: URL) {
        problem = nil
        let rights = file.startAccessingSecurityScopedResource()
        defer { if rights { file.stopAccessingSecurityScopedResource() } }
        let copy = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).gluonbackup")
        do {
            try FileManager.default.copyItem(at: file, to: copy)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: copy.path(percentEncoded: false))
            dropBackup()
            backup = Backup(file: copy)
        } catch { problem = String(localized: "Couldn’t read that file.") }
        // AirDrop leaves a copy of its own with us.
        if file.path(percentEncoded: false).contains("/Inbox/") { try? FileManager.default.removeItem(at: file) }
    }
    func dropBackup() {
        if let b = backup { try? FileManager.default.removeItem(at: b.file) }
        (backup, problem) = (nil, nil)
    }

    /// `password` opens the backup, `new` the vault on this phone.
    func bring(_ b: Backup, password: String, new: String) async {
        await replace(new) { vault in
            // Only one that is complete replaces what is here.
            _ = try await vault.bring(b.file, .password(password), newPassword: new)
        } then: { [self] in dropBackup() }
    }
    /// An empty vault on this phone, to be filled by sync. What was here is gone, but the Mac has it.
    func startEmpty(password: String) async {
        let hint = sync?.hint
        await replace(password, check: { vault in
            if let hint, try await !vault.fits(password, hint) { throw OtherPassword() }
        }) { try await $0.startEmpty(password: password) }
    }
    /// The same, for a phone that comes in with the Secret Key. Not where items would be lost by a wrong password.
    func startByKey(_ code: String, password: String) async {
        guard let sync, step == .empty || step == .open && items.isEmpty else { return }
        sync.prepare(code, password: password)
        guard sync.key != nil else { return }
        await replace(password) { try await $0.startEmpty(password: password) }
        sync.forgetPassword()
    }
    /// Nothing is touched unless `check` lets it.
    private func replace(_ new: String, check: (PhoneVault) async throws -> Void = { _ in }, _ fill: (PhoneVault) async throws -> Void, then: () -> Void = {}) async {
        guard let vault, let home, !working else { return }
        await work { [self] mine in
            try await check(vault)
            guard mine == turn else { return }
            sync?.stop()
            if step == .open { (items, step) = ([], .locked) }
            editing = nil
            await closing?.value
            _ = try await vault.look()
            try await fill(vault)
            // The old way in opens nothing any more.
            Latch.remove(home)
            let kept = try await vault.unlock(password: new)
            do { try Latch(kept).save(home) } catch { Latch.remove(home) }
            then()
            try await opened(mine)
        }
    }

    /// Only this copy. The vault on the Mac stays.
    func remove() async {
        guard let home else { return }
        lock()
        editing = nil
        await closing?.value
        do { try home.removeAll() } catch { return step = .stuck(said(Failure.storage)) }
        await look()
    }

    // MARK: Changing items

    /// Only once it is in step with the owner's other devices. Else the next backup from the Mac would undo it.
    var canEdit: Bool { step == .open && sync?.state?.situation == .on }
    private var sharing: Sharing { sync?.sharing ?? Sharing() }
    /// Not what someone else lets the owner only read. The vault would refuse it.
    func canChange(_ item: Item) -> Bool { canEdit && sharing.mayChange(item) }
    /// Not while only a vault is in view that takes nothing from the owner.
    var canAdd: Bool { if case .space(let s) = filter { canEdit && sharing.takes(s) } else { canEdit } }
    /// What is in a vault of someone else stays there.
    func places(for item: Item) -> [Space] { sharing.places(for: item, among: spaces) }
    func isShared(_ s: Space) -> Bool { s.isTheirs || !sharing.given(s).isEmpty }
    /// The first one is where everything goes that nobody has thought about.
    func canShare(_ s: Space) -> Bool { canEdit && !s.isFirst && !s.isTheirs }
    /// One of someone else only once they have ended it.
    func canDrop(_ s: Space) -> Bool { canEdit && !s.isFirst && sharing.received(s) == nil }

    func add() { if canEdit, editing == nil { editing = Editing() } }
    /// With a password that was made before there was an item for it.
    func add(secret: String) {
        add()
        guard let e = editing, e.item == nil, e.draft.secret.isEmpty else { return }
        (e.draft.secret, e.made) = (secret, secret)
    }
    func edit(_ item: Item) { if canChange(item), editing == nil, !item.damaged { editing = Editing(item) } }
    /// Gives up what was typed.
    func dropEditing() { if editing?.saving != true { editing = nil } }

    func save() async {
        guard let vault, let e = editing, canEdit, !e.saving, !e.conflict, e.draft.isComplete else { return }
        touched()
        e.completeSites()
        let (mine, patch) = (turn, e.draft.patch)
        (e.saving, e.problem) = (true, nil)
        defer { e.saving = false }
        do {
            if let item = e.item {
                if patch != Patch() { try await vault.edit(item, patch) }
            } else {
                let id = try await vault.add(e.draft.kind, patch, request: e.request)
                // It was added while only this vault was in view, so it belongs there.
                if case .space(let s) = filter, mine == turn, let new = try? await vault.items().first(where: { $0.id == id }) {
                    var shelf = new.shelf
                    shelf.space = s.id
                    try? await vault.arrange(new, shelf)
                }
            }
            // Also if it was locked meanwhile: the vault finishes what it has begun.
            if editing === e { editing = nil }
            if mine == turn {
                await changed()
                tell(String(localized: "Saved"))
            }
        } catch Failure.revisionConflict { e.conflict = true } catch {
            // After a lock it is all still there for the next try.
            if mine == turn { e.problem = said(error) }
        }
    }
    func delete(_ item: Item) async {
        touched()
        guard canEdit, await value({ try await $0.delete(item) }) != nil else { return }
        await changed()
        tell(String(localized: "Deleted"))
    }
    /// Changes only how the owner keeps it, so a tap is enough.
    func arrange(_ item: Item, said: String? = nil, _ change: (inout Shelf) -> Void) async {
        touched()
        var new = item.shelf
        change(&new)
        let shelf = new
        guard canEdit, shelf != item.shelf, await value({ try await $0.arrange(item, shelf) }) != nil else { return }
        await changed()
        if let said { tell(said) }
    }
    /// A new one comes into view, so that what is added next belongs there.
    func name(_ draft: SpaceName) async {
        touched()
        guard canEdit, let id = await value({ try await $0.name(draft.space, draft.result) }) else { return }
        await changed()
        if draft.space == nil, let new = spaces.first(where: { $0.id == id }) { filter = .space(new) }
    }
    func move(_ item: Item, _ draft: SpaceDraft) async {
        touched()
        guard canEdit else { return }
        var id = draft.result ?? spaces.first { $0.name == draft.typed }?.id
        if id == nil { id = await value { try await $0.name(nil, draft.typed) } }
        guard let id else { return }
        if id == item.shelf.space { await changed() } else { await arrange(item) { $0.space = id } }
    }
    /// Nothing in it is lost.
    func drop(_ space: Space, trash: Bool) async {
        touched()
        guard canEdit, await value({ try await $0.drop(space, trash: trash) }) != nil else { return }
        await changed()
        tell(String(localized: "The vault is deleted"))
    }
    /// It can be taken out again, so nothing is asked.
    func trash(_ item: Item) async {
        let away = item.shelf.trashed == nil
        await arrange(item, said: away ? String(localized: "Moved to the trash") : String(localized: "It’s back among your items")) { $0.trashed = away ? .now : nil }
    }
    func emptyTrash() async {
        touched()
        guard canEdit, await value({ try await $0.emptyTrash() }) != nil else { return }
        await changed()
        tell(String(localized: "The trash is empty"))
    }
    func files(_ item: Item) async -> [ItemFile] { await value { try await $0.files(item) } ?? [] }
    /// What the owner picked in Files. It stays there as well.
    func attach(_ file: URL, name: String? = nil, to item: Item) async {
        touched()
        let rights = file.startAccessingSecurityScopedResource()
        defer { if rights { file.stopAccessingSecurityScopedResource() } }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let request = UUID()
        guard canEdit, await value({ (vault: PhoneVault) async throws -> Void in
            guard size <= ItemFile.most else { throw Failure.fileTooLarge }
            do { try await vault.add(file, name: name ?? file.lastPathComponent, to: item, request: request) } catch Failure.resourceLimit { throw Failure.fileTooLarge }
        }) != nil else { return }
        await changed()
        tell(String(localized: "The file is in the vault now"))
    }
    /// A photo arrives as its contents, so it passes through a file of ours.
    func attach(photo: Data, ending: String, to item: Item) async {
        guard let folder = try? Self.newFolder() else { return }
        defer { Self.dropOpened() }
        let now = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let name = String(localized: "Photo \(now)") + "." + ending, file = folder.appending(path: "photo")
        guard (try? photo.write(to: file)) != nil else { return }
        await attach(file, name: name, to: item)
    }
    func remove(_ file: ItemFile, of item: Item) async {
        touched()
        guard canEdit, await value({ try await $0.remove(file, of: item) }) != nil else { return }
        await changed()
        tell(String(localized: "The file is deleted"))
    }
    /// To be looked at, or handed on from there. Not encrypted while it is open.
    func open(_ file: ItemFile, of item: Item) async -> URL? {
        touched()
        guard let folder = try? Self.newFolder() else { return nil }
        let place = folder.appending(path: file.safeName)
        return await value { try await $0.save(file, of: item, to: place) } == nil ? nil : place
    }
    private static let openFiles = URL.temporaryDirectory.appending(path: "open-files", directoryHint: .isDirectory)
    private static func newFolder() throws -> URL {
        dropOpened()
        try FileManager.default.createDirectory(at: openFiles, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        return openFiles
    }
    static func dropOpened() { try? FileManager.default.removeItem(at: openFiles) }
    func duplicate(_ item: Item) async {
        touched()
        let title = String(localized: "Copy of \(item.title)")
        guard canEdit, await value({ try await $0.duplicate(item, title: title.utf8.count > 200 ? item.title : title) }) != nil else { return }
        await changed()
        tell(String(localized: "There’s a copy of it now"))
    }

    // MARK: Passwords that were made

    func keepMade(_ password: String, site: String) async {
        guard let vault, canEdit, (try? await vault.keepMade(password, site: site)) != nil else { return }
        sync?.hurry()
    }
    func made() async -> [Made]? { await value { try await $0.made() } }
    func words() async -> [String]? { await value { try await $0.words() } }
    func reveal(_ m: Made) async -> String? {
        touched()
        return await value { try await $0.reveal(m.id, .secret) }
    }

    /// The other devices should have it before the owner leaves the app.
    private func changed() async {
        await reload()
        sync?.hurry()
        sync?.tend()
    }

    // MARK: One item

    func advice(_ item: Item) -> [String] { item.advice(reviews[item.id]) }
    func isListed(_ item: Item) -> Bool { filter.lists(item, lacksCode: { reviews[$0.id]?.lacksCode == true }) { !advice($0).isEmpty } }

    func reveal(_ item: Item, _ part: SecretPart) async -> String? {
        touched()
        return await value { try await $0.reveal(item.id, part) }
    }
    func code(_ item: Item) async -> Code? {
        await value {
            let now = Date()
            let c = try await $0.code(item.id, at: now)
            return Code(text: c.code, until: now.addingTimeInterval(Double(c.left)))
        }
    }
    func copyCode(_ item: Item) async {
        if let c = await code(item) { put(c.text) }
    }
    /// The code of now, and then each one that follows, for as long as it is looked at.
    func follow(_ item: Item, _ show: (Code?) -> Void) async {
        while !Task.isCancelled, let c = await code(item) {
            show(c)
            try? await Task.sleep(for: .seconds(max(0.2, c.until.timeIntervalSinceNow)))
        }
        show(nil)
    }
    /// The owner does not want to wait for the next exchange.
    func syncNow() async {
        touched()
        guard let sync, sync.isOn else { return }
        sync.hurry()
        sync.tend()
        // It goes on beside this, and tells by itself what has arrived.
        try? await Task.sleep(for: .seconds(1))
        await sync.refresh()
    }
    func copy(_ item: Item, _ part: SecretPart) async {
        if let s = await reveal(item, part) { put(s) }
    }
    /// Not to the owner's other devices, and gone after a while.
    func put(_ text: String) {
        touched()
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(Double(clearsAfter))])
        tell(String(localized: "Copied. It’s cleared after \(String(clearsAfter)) seconds."))
    }
    func tell(_ text: String) {
        note = text
        UIAccessibility.post(notification: .announcement, argument: text)
        Task {
            try? await Task.sleep(for: .seconds(3))
            if note == text { note = nil }
        }
    }
    private func value<T: Sendable>(_ ask: (PhoneVault) async throws -> T) async -> T? {
        guard let vault, step == .open else { return nil }
        let mine = turn
        do {
            let v = try await ask(vault)
            return mine == turn ? v : nil
        } catch {
            if mine == turn { tell(said(error)) }
            return nil
        }
    }

    private func work(_ act: (Int) async throws -> Void) async {
        guard !working else { return }
        (working, problem) = (true, nil)
        defer { working = false }
        turn += 1
        let mine = turn
        do { try await act(mine) } catch { if mine == turn { problem = said(error) } }
        // The app left the screen meanwhile. If it is back already, nobody else looks.
        if mine != turn, UIApplication.shared.applicationState == .active { await look() }
    }

    #if targetEnvironment(simulator)
    /// To look at the screens and to test them.
    func show(_ new: [Item]) { (items, step) = (new, .open) }
    #endif
}
