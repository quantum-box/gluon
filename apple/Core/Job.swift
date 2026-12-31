import Foundation
import Observation

/// What failed, what is certain and what to do.
public struct Trouble: Equatable, Sendable {
    public let title: String
    public let detail: String
    /// Tells the same slip made twice apart, so that it is said twice.
    public internal(set) var attempt = 0
    package init(_ title: String, _ detail: String) { (self.title, self.detail) = (title, detail) }
}

/// The password or the recovery code of today, whichever the owner has.
public struct Entry: Sendable {
    public var usesCode = false {
        didSet { if usesCode != oldValue { text = "" } }
    }
    public var text = ""
    public init() {}
    var credential: Credential { usesCode ? .recoveryCode(text) : .password(text) }
}

/// One long job, from its first page to its last. A lock ends it, with everything typed or shown in it.
///
/// No page asks to type something back. That a new recovery code can be read again is proved with the file it was
/// saved in; for paper the owner's word counts (see docs/adr/0002).
@MainActor @Observable
public final class Job {
    public enum Kind: Sendable { case firstRun, recovery, rotation, importing, rescue, restore, startOver, backup, verify }
    public enum Page: Sendable {
        /// The permission for the background part. Only if macOS holds it back.
        case allow
        /// A file to read, or what opens the vault now.
        case file, credential
        /// What was found, before anything changes.
        case found
        /// The new master password, and a new recovery code.
        case password, save
        case last, done
    }
    /// How a new code has left Gluon.
    public enum Kept: Sendable { case file, printed, copied }

    public let kind: Kind
    public private(set) var page: Page
    /// For steps that the agent asks the owner about.
    public let asking: Asking
    public private(set) var busy = false
    public private(set) var problem: Trouble?
    /// The step that changes something has begun.
    public private(set) var committing = false
    private let model: AppModel
    /// A vault that this job replaces.
    public let hadVault: Bool

    public var entry = Entry()
    /// The one that is read, and the only one that is restored.
    public private(set) var file: URL?
    private var checkedFile: FileHandle?
    private var attempts = 0
    /// The last page has only just come. The second click of a double click must not be the one that replaces
    /// everything, before anybody has read what it does.
    public private(set) var tooSoon = false
    /// A lock has ended it, and it holds nothing any more.
    private var over = false

    /// The new master password, typed once.
    public var password = "" {
        didSet { if password != oldValue { judge() } }
    }
    /// Of what was judged last, so that it does not flicker while the owner types.
    public private(set) var strength: Strength?
    private var judged = ""

    private var code = ""
    /// The code, while the owner copies it from the screen.
    public private(set) var shown: String?
    public private(set) var kept: Kept?
    /// It may be on paper, although nobody has said so.
    private var onPaper = false
    /// The vault has taken it, or may have. From then on nothing of it is thrown away.
    public private(set) var counts = false
    private var saved: CodeFile?
    /// What the vault's last no means for a code that has left Gluon.
    private var aftermath = ""
    /// The code as it was read from the file, or as it stands on paper.
    private var proved = ""

    public private(set) var report: Report?
    public private(set) var found: Found?
    public private(set) var preview: ImportPreview?
    /// Which of the items in the export to take. None at first.
    public internal(set) var chosen: Set<Int> = []
    /// It may have been carried out. Only the very same import can be repeated without taking anything twice.
    public private(set) var hasTried = false
    private var vault: Rescuable?
    /// What opened the vault or the file at the first step, and then what opens the new vault.
    private var credential: Credential?
    /// One import, also if it has to be repeated.
    private let request = UUID()

    public init(_ kind: Kind, _ model: AppModel) {
        (self.kind, self.model, asking) = (kind, model, model.newAsking())
        hadVault = model.phase != .new
        page = switch kind {
        case .firstRun: model.phase == .new ? .password : .allow
        case .startOver: .password
        case .recovery, .rotation, .backup: .credential
        case .importing, .rescue, .restore, .verify: .file
        }
        // Whoever forgot the password has only that one.
        if kind == .rotation, model.openedByCode { entry.usesCode = true }
        model.made(self)
    }

    public var working: Bool { busy || asking.waiting }
    /// A new password or a new code is made up or shown, which a lock would throw away.
    public var holdsNew: Bool { [.password, .save, .last].contains(page) }
    /// A code is outside that does not open anything yet.
    public var leavesCode: Bool { !counts && (kept != nil || onPaper) && [.password, .save, .last].contains(page) }
    /// Nothing is lost if another job takes its place.
    var canGiveWay: Bool { [.allow, .done].contains(page) || kind == .firstRun && page == .password && !working }
    /// The new vault is there. Only its recovery code is missing.
    public var isMade: Bool { page == .save && [.firstRun, .startOver, .rescue, .restore].contains(kind) }

    /// A stolen password would open the new vault just as well. Known here only if it was typed at the start.
    public var isSameAsNow: Bool {
        guard kind == .rotation, case .password(let now)? = credential else { return false }
        return !password.isEmpty && password == now
    }

    /// Why this job cannot end well now. Said before anything is made, not after.
    public var blocked: Trouble? {
        let damaged = model.items.contains(where: \.damaged)
        let stale = L("The record of the latest state could not be updated. Lock the vault and open it again before you start.")
        let halfway = L("The change of keys stopped halfway. First start it again or undo it.")
        switch kind {
        case .rotation:
            if damaged { return Trouble(L("The keys cannot be replaced now"), L("There is an item that cannot be read. Delete that item first.")) }
            return model.status == .unconfirmed ? Trouble(L("The keys cannot be replaced now"), stale) : nil
        case .backup:
            return damaged ? Trouble(L("No backup can be made now, because of an item that cannot be read"), L("Backups work again after you delete that item.")) : nil
        case .recovery, .importing:
            let title = kind == .recovery ? L("No code can be registered now") : L("Nothing can be brought in now")
            return model.status == .unconfirmed ? Trouble(title, stale) : model.status == .interrupted ? Trouble(title, halfway) : nil
        case .firstRun, .rescue, .restore, .startOver, .verify:
            return nil
        }
    }
    /// Where a backup probably is.
    public var backupFolder: URL? { model.backups.map { URL(filePath: $0.folder) } }
    /// A replacement that stopped halfway is done again from the start.
    public var repeats: Bool { kind == .rotation && model.status == .interrupted }

    /// Whether the filled button may be pressed.
    public var ready: Bool {
        guard !working, !over else { return false }
        switch page {
        case .credential: return blocked == nil && !entry.text.isEmpty
        case .file: return blocked == nil && (kind == .importing || (file != nil || kind == .rescue) && !entry.text.isEmpty)
        case .found: return kind != .importing || !chosen.isEmpty
        case .password: return isChosen
        case .last: return !tooSoon && isChosen
        case .allow, .save, .done: return true
        }
    }

    private var isChosen: Bool { strength?.isEnough == true && judged == password && !isSameAsNow }

    // MARK: Going on

    /// The filled button, wherever it only goes on inside the job.
    public func next() async {
        guard ready else { return }
        problem = nil
        switch page {
        case .credential: await prepare()
        case .file: await readBackup()
        case .found: if kind == .importing { await commit() } else { go(.password) }
        case .password: if kind == .rotation { go(proved.isEmpty ? .save : .last) } else { await commit() }
        case .last: await commit()
        case .allow, .save, .done: break
        }
    }

    /// The one way back, where there is one.
    public func back() {
        guard !working else { return }
        if kind == .rotation, [.save, .last].contains(page) { go(.password) }
    }

    private func go(_ to: Page) {
        problem = nil
        asking.forget()
        (page, shown) = (to, nil)
        if to == .last { wait() }
        if model.job === self { model.paper(holdsNew) }
    }

    private func wait() {
        let time = model.readingTime
        guard time > .zero else { return }
        tooSoon = true
        Task { [weak self] in
            try? await Task.sleep(for: time)
            self?.tooSoon = false
        }
    }
    private func fail(_ t: Trouble) {
        attempts += 1
        var t = t
        t.attempt = attempts
        problem = t
    }

    /// The owner's own choice. Not once a file is being read or was read: its page tells what is in that one.
    public func choose(_ new: URL) {
        guard page == .file, !working, !over else { return }
        (file, problem) = (new, nil)
    }

    public func stop() {
        guard !working else { return }
        throwAway()
        model.end(self)
    }

    /// Nobody looks at it any more. A code is one press away, and what is saved or printed of it stays good. The
    /// new password has to be typed again, so a replacement goes back to where that is asked for.
    func putAway() {
        (entry.text, shown) = ("", nil)
        guard !working else { return }
        password = ""
        if kind == .rotation, [.save, .last].contains(page) { go(.password) }
    }

    /// After a lock. Whatever still holds this job, a panel that is open for one, finds nothing in it.
    func drop() {
        over = true
        asking.forget()
        if !committing { throwAway() }
        (entry, credential, password, judged, code, proved, shown) = (Entry(), nil, "", "", "", "", nil)
        (checkedFile, vault, saved) = (nil, nil, nil)
    }

    /// The code in it will never open anything, so it would only mislead.
    private func throwAway() {
        guard leavesCode else { return }
        guard let old = saved else { return model.unfinished = nil }
        saved = nil
        Task { [model] in await Self.discard(old, model) }
    }
    /// It is noted until it is gone.
    private static func discard(_ old: CodeFile, _ model: AppModel) async {
        _ = try? await background { old.discard() }
        if model.unfinished?.file == old { model.unfinished = nil }
    }
    /// The app ends, so nothing would be left to do it later.
    func quit() {
        guard leavesCode, !committing else { return }
        saved?.discard()
        (saved, model.unfinished) = (nil, nil)
    }
    private func note() { model.unfinished = saved != nil || onPaper ? Unfinished(file: saved, onPaper: onPaper) : nil }

    /// What the owner has to know if a lock ends this job here.
    func whatIsLeft(because why: String) -> String? {
        let export = L("The exported file is still there. It is not encrypted, so please delete it.")
        if kind == .importing {
            switch page {
            case .done: return export
            case .found where committing || hasTried: return sentences(L("It is not certain that the items were brought in. Open the vault and check before you bring them in again."), export)
            case .found: return sentences(L("\(why), so the import was stopped. Nothing was brought in."), export)
            default: return nil
            }
        }
        // What was already under way tells its own end.
        guard !committing, holdsNew, kind == .rotation || leavesCode else { return nil }
        return sentences(L("\(why), so what you had started was stopped."), kind == .rotation ? L("Your current password and recovery code still work.") : "", leavesCode ? uselessCode : "")
    }
    private var uselessCode: String { Unfinished.useless(file: kept == .file, paper: onPaper) }
    /// What a new code is worth if the owner ends it here, and what is as good as before.
    public var ifStopped: String {
        let stays = switch kind {
        case _ where isMade: L("You can go on using your vault.")
        case .recovery: L("If you have an earlier recovery code, it still works.")
        case .rotation: L("Your current password and recovery code go on working.")
        default: hadVault ? L("Your current vault stays as it is.") : L("Nothing has changed yet.")
        }
        return sentences(uselessCode, stays)
    }

    // MARK: The new password

    /// Only when the owner asks for it.
    public func suggest() async {
        await attempt({ Trouble(L("Six words could not be suggested"), AppModel.describe($0)) }) { [self] in
            let words = try await model.suggestWords()
            guard !over else { return }
            password = words.joined(separator: "-")
        }
    }

    private func judge() {
        let asked = password
        guard !asked.isEmpty else { return strength = nil }
        Task {
            let new = try? await model.strength(asked)
            if password == asked { (strength, judged) = (new, asked) }
        }
    }

    // MARK: The new recovery code

    /// Made only now, so that putting it off leaves nothing behind.
    private func makeCode() async -> Bool {
        guard code.isEmpty else { return true }
        guard let credential else { return false }
        await attempt({ Trouble(L("The recovery code could not be made"), AppModel.describe($0)) }) {
            let new = kind == .rotation ? try await model.prepareRotation(credential) : try await model.prepareRecovery(credential)
            guard !over else { throw Failure.sessionExpired }
            code = new
        }
        return problem == nil && !code.isEmpty
    }

    /// Writes the page that `draw` makes, and lets the code count only if `read` finds it in that file again.
    public func save(
        to place: URL, draw: @escaping @Sendable (String) -> Data?, read: @escaping @Sendable (Data) -> String?,
        isShared: (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) }
    ) async {
        guard page == .save, ready else { return }
        guard !isShared(place.deletingLastPathComponent()) else {
            return fail(Trouble(L("This place is sent to iCloud"), L("Other copies would remain. Choose a place that is only on this Mac, such as Downloads, or a USB drive.")))
        }
        problem = nil
        guard await makeCode() else { return }
        let code = code
        await attempt({
            $0 as? Failure == .alreadyExists
                ? Trouble(L("There is already a file with this name"), L("It will not be replaced, so please choose another name"))
                : Trouble(L("It could not be saved"), L("Check that the disk has free space, or choose another place. The recovery code has not changed."))
        }) {
            let page = try await background {
                guard let page = draw(code) else { throw Failure.storage }
                return page
            }
            guard !over else { throw Failure.sessionExpired }
            let file = CodeFile(page, at: place)
            model.unfinished = Unfinished(file: file, onPaper: onPaper) // before there is a file
            do { proved = try await background { try file.write(page, with: code, read: read) } } catch {
                if !over { note() }
                throw error
            }
            guard !over else {
                proved = ""
                await Self.discard(file, model)
                throw Failure.sessionExpired
            }
            (saved, kept) = (file, .file)
        }
        if problem == nil { await register() }
    }

    /// For those who copy it by hand.
    public func show() async {
        guard page == .save, ready, await makeCode() else { return }
        (shown, onPaper) = (code, true)
        note()
    }
    public func hide() { shown = nil }

    /// Hands out the code to be printed. `print` returns whether the owner went on with it.
    public func print(_ print: @MainActor (String) async -> Bool) async {
        guard page == .save, ready, await makeCode() else { return }
        let before = onPaper
        (shown, onPaper) = (nil, true) // a lock or the end of the app may come before the answer
        note()
        let printed = await print(code)
        guard !over, !counts else { return }
        if printed { kept = .printed } else { onPaper = before }
        note()
    }

    /// The owner says that it is on paper. Nothing checks that.
    public func isOnPaper() async {
        guard page == .save, ready, shown != nil || kept == .printed, !code.isEmpty else { return }
        problem = nil
        if shown != nil { kept = .copied }
        (saved, proved) = (nil, code)
        await register()
    }

    /// The vault opens itself with the code before it counts.
    private func register() async {
        if kind == .rotation { return go(.last) }
        let proved = proved
        (committing, model.notice) = (true, nil)
        await attempt({ Trouble(L("It could not be registered"), why($0)) }) {
            try await handIn(.confirmRecovery) { try await model.confirmRecovery(kept: proved) }
        }
        committing = false
        if model.notice != nil { return model.end(self) }
        guard problem == nil else { return }
        if [.firstRun, .startOver].contains(kind) { model.end(self) } else { go(.done) }
    }

    /// Gives the new code to the vault. It is worth nothing only if the vault says so.
    private func handIn(_ op: Op, _ work: () async throws -> Void) async throws {
        let file = saved
        model.unfinished?.asked = op.rawValue
        aftermath = ""
        do { try await work() } catch {
            if AppModel.isUnclear(op, error) { (counts, saved, model.unfinished) = (true, nil, nil) } else {
                // A file that was saved a moment ago is taken away again. Everything else is for the owner to do.
                if onPaper || op == .rotate { aftermath = uselessCode }
                forgetCode()
                if let file { await Self.discard(file, model) } else { model.unfinished = nil }
            }
            throw error
        }
        (counts, saved, model.unfinished, model.savedCode) = (true, nil, nil, file?.place)
    }
    /// The next try makes another one.
    private func forgetCode() { (saved, kept, code, proved, shown, onPaper) = (nil, nil, "", "", nil, false) }
    private func why(_ error: any Error) -> String {
        let text = AppModel.describe(error)
        return aftermath.isEmpty ? text : sentences(text.ended, aftermath)
    }

    /// Without a code for now. The vault says so until there is one.
    public func later() {
        guard isMade, !working else { return }
        if [.firstRun, .startOver].contains(kind) { stop() } else {
            throwAway()
            forgetCode()
            go(.done)
        }
    }

    // MARK: Reading something first

    private func attempt(_ explain: (any Error) -> Trouble, _ work: () async throws -> Void) async {
        guard !busy else { return }
        (busy, problem) = (true, nil)
        do { try await work() } catch { fail(explain(error)) }
        busy = false
    }

    /// Takes what was typed. A password goes at once if it was wrong. 74 characters are not typed again for
    /// one slip.
    private func open(_ title: String, _ detail: (_ byCode: Bool) -> String, _ work: (Credential) async throws -> Void) async {
        let (given, code) = (entry.credential, entry.usesCode)
        var more = code || entry.text.needsEye ? "" : String.eyeHint
        // Touch ID may go on opening it for days, and then nothing would.
        if !code, model.lacksCode, [.recovery, .rotation, .backup].contains(kind) {
            more = sentences(more, L("There is no recovery code yet either, so if you cannot remember the password, you will lose access sooner or later. While the vault is open, copy your important items to another place."))
        }
        await attempt({ error in
            switch error as? Failure {
            case .unlockFailed: Trouble(title, sentences(detail(code), more))
            case .notFound where file != nil: Trouble(title, L("The file was not found. Please choose it again"))
            case .codeMistyped: Trouble(title, L("The recovery code has a typing mistake. Please compare it once more"))
            default: Trouble(title, AppModel.describe(error))
            }
        }) {
            do { try await work(given) } catch {
                if error as? Failure == .unlockFailed { entry.text = "" }
                throw error
            }
            guard !over else { throw Failure.sessionExpired }
            entry.text = ""
            credential = given
        }
    }

    private func prepare() async {
        await open(L("It could not be checked"), { $0 ? L("The recovery code is wrong, or the vault is damaged. Nothing has changed.") : L("The password is wrong, or the vault is damaged. Nothing has changed.") }) {
            code = kind == .recovery ? try await model.prepareRecovery($0) : try await model.prepareRotation($0)
        }
        if problem == nil { go(kind == .recovery ? .save : .password) }
    }

    private func readBackup() async {
        guard let file else { return }
        let unharmed = model.phase == .new ? "" : L("Your current vault is not affected.")
        await open(L("The file could not be opened"), { sentences($0 ? L("The recovery code is wrong, or the file is damaged.") : L("The password is wrong, or the file is damaged."), unharmed) }) {
            let open = try FileHandle.chosen(file)
            report = kind == .verify ? try await model.verifyBackup(open, $0) : try await model.checkBackup(open, $0)
            if kind == .restore { checkedFile = open }
        }
        if problem == nil { go(kind == .verify ? .done : .found) }
    }

    /// Reads a vault that was stopped, and changes nothing. Then this job takes the window.
    public func examine(_ v: Rescuable) async {
        guard kind == .rescue, page == .file, ready else { return }
        await open(L("The contents could not be examined"), { $0 ? L("The recovery code is wrong, or the contents are damaged. Nothing has changed. You can also try your password.") : L("The password is wrong, or the contents are damaged. Nothing has changed. You can also try your recovery code.") }) {
            found = try await model.examine(v, $0)
        }
        guard problem == nil else { return }
        (vault, page) = (v, .found)
        model.take(self)
    }

    /// Under a name that the owner has just chosen.
    public func backUp(to place: URL) async {
        guard kind == .backup, ready else { return }
        await open(L("The backup could not be made"), { $0 ? L("The recovery code is wrong, or the vault is damaged. No file was left behind.") : L("The password is wrong, or the vault is damaged. No file was left behind.") }) {
            report = try await model.backup(to: place, $0)
        }
        if problem == nil { file = place; go(.done) } else if FileManager.default.fileExists(atPath: place.path(percentEncoded: false)) {
            fail(Trouble(L("There is already a file with this name"), L("It will not be replaced, so please choose another name")))
        }
    }

    public func readExport(_ chosen: URL) async {
        guard kind == .importing, page == .file, ready else { return }
        file = chosen
        await attempt({ error in
            error as? Failure == .notAnExport
                ? Trouble(L("This file cannot be read"), L("In the other app, export again as .csv, or as .1pux in 1Password. Nothing was brought in."))
                : Trouble(L("This file cannot be read"), AppModel.describe(error))
        }) { preview = try await model.previewImport(chosen) }
        if problem == nil { go(.found) }
    }

    public func pick(_ new: Set<Int>) {
        if !working, !hasTried { chosen = new }
    }

    // MARK: The step that changes something

    private func commit() async {
        let (now, new, proved) = (credential, password, proved)
        model.notice = nil
        committing = true
        switch kind {
        case .firstRun:
            await attempt({ Trouble(L("The vault could not be made"), AppModel.describe($0)) }) { try await model.create(password: new) }
        case .rotation:
            await attempt({ Trouble(L("The keys were not replaced"), why($0)) }) { try await rotate(proved, new) }
        case .rescue:
            await attempt({ Trouble(L("The items could not be moved"), AppModel.describe($0)) }) {
                guard let vault, let now else { throw Failure.badRequest }
                try await model.rescue(vault, now, newPassword: new)
            }
        case .restore:
            guard let file = checkedFile, let now else { break }
            // Giving up a vault that may still work is for the agent to ask about.
            if model.phase == .new {
                await attempt({ Trouble(L("The backup could not be restored"), AppModel.describe($0)) }) { try await model.restore(file, now, newPassword: new) }
            } else {
                await ask { try await $0.restore(file, now, newPassword: new, settingAside: true) }
            }
        case .startOver: await ask { try await $0.create(password: new, startingOver: true) }
        case .importing:
            await ask { [self, request, chosen] in
                do { try await $0.commitImport(request: request, chosen) } catch {
                    if AppModel.isUnclear(.commitImport, error) { hasTried = true }
                    throw error
                }
            }
        case .recovery, .backup, .verify: break
        }
        committing = false
        // Which password counts now is told where the owner has to type it.
        if model.notice != nil { return model.end(self) }
        guard problem == nil, asking.outcome == .none, kind != .rotation else { return }
        if kind == .importing { return go(.done) }
        // The new vault is open. What opens it is needed once more, for its recovery code.
        (credential, password, checkedFile, vault) = (.password(new), "", nil, nil)
        go(.save)
    }

    private func rotate(_ kept: String, _ new: String) async throws {
        do { try await handIn(.rotate) { try await model.rotate(kept: kept, newPassword: new) } } catch {
            if !counts, !over { go(.password) } // a password that was used before is the likeliest reason
            throw error
        }
    }

    private func ask(_ work: @escaping @MainActor (AppModel) async throws -> Void) async {
        await asking(refused: L("Canceled. Nothing was changed")) { [model] in
            try await work(model)
            return nil
        }
    }
}
