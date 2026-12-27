import Foundation
import Observation

/// What failed, what is certain and what to do.
public struct Trouble: Equatable, Sendable {
    public let title: String
    public let detail: String
    /// Tells the same slip made twice apart, so that it is said twice.
    public internal(set) var attempt = 0
    init(_ title: String, _ detail: String) { (self.title, self.detail) = (title, detail) }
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
@MainActor @Observable
public final class Job {
    public enum Kind: Sendable { case firstRun, recovery, rotation, importing, rescue, restore, startOver, backup, verify }
    public enum Page: Sendable {
        /// What it does and costs, and the permission for the background part.
        case about, allow
        /// A file to read, or what opens the vault now.
        case file, credential
        /// What was found, before anything changes.
        case found
        case code, typeCode, words, typeWords
        case last, done
    }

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
    /// The window was closed. Until somebody uses it again, no page may show what is copied onto paper.
    private var away = false
    /// The last page has only just come. The second click of a double click must not be the one that replaces
    /// everything, before anybody has read what it does.
    public private(set) var tooSoon = false
    /// A lock has ended it, and it holds nothing any more.
    private var over = false
    public var understood = false
    /// "Restore a backup" was asked for before the background part was allowed.
    public private(set) var restores = false

    /// The suggestion. Stays the same until the owner asks for another one or the job ends.
    public private(set) var words: [String] = []
    /// The owner's own password in its place.
    public var own: String? {
        didSet { if own != oldValue { judge() } }
    }
    public private(set) var strong = false
    public private(set) var code = ""
    /// What was typed from the paper.
    public var typed = ""
    private var typedCode = ""

    public private(set) var report: Report?
    public private(set) var found: Found?
    public private(set) var preview: ImportPreview?
    private var vault: Rescuable?
    /// What opened the vault or the file at the first step.
    private var credential: Credential?
    /// One import, also if it has to be repeated.
    private let request = UUID()

    public init(_ kind: Kind, _ model: AppModel) {
        (self.kind, self.model, asking) = (kind, model, model.newAsking())
        hadVault = model.phase != .new
        page = switch kind {
        case .firstRun, .rotation, .startOver: .about
        case .recovery, .backup: .credential
        case .importing, .rescue, .restore, .verify: .file
        }
        model.made(self)
    }

    public var working: Bool { busy || asking.waiting }
    /// Something is on paper that only this job gives a meaning.
    public var onPaper: Bool { [.code, .typeCode, .words, .typeWords, .last].contains(page) }
    var password: String { own ?? words.joined(separator: "-") }
    /// A stolen password would open the new vault just as well. Known here only if it was typed at the start.
    public var isSameAsNow: Bool {
        guard kind == .rotation, case .password(let now)? = credential else { return false }
        return !password.isEmpty && password == now
    }

    /// Why this job cannot end well now. Said before anything is on paper, not after.
    public var blocked: Trouble? {
        let damaged = model.items.contains(where: \.damaged)
        let stale = "控えを更新できていません。ロックして開き直してから、もう一度始めてください。"
        let halfway = "鍵の入れ替えが途中で止まっています。先に、やり直すか取り消してください。"
        switch kind {
        case .rotation:
            if damaged { return Trouble("今は入れ替えられません", "読めない項目があります。先に、その項目を削除してください。") }
            return model.status == .unconfirmed ? Trouble("今は入れ替えられません", stale) : nil
        case .backup:
            return damaged ? Trouble("読めない項目があるので、今は作れません", "その項目を削除すると、また作れます。") : nil
        case .recovery, .importing:
            let title = kind == .recovery ? "今は登録できません" : "今は取り込めません"
            return model.status == .unconfirmed ? Trouble(title, stale) : model.status == .interrupted ? Trouble(title, halfway) : nil
        case .firstRun, .rescue, .restore, .startOver, .verify:
            return nil
        }
    }
    /// A replacement that stopped halfway is done again from the start.
    /// Where a backup probably is.
    public var backupFolder: URL? { model.backups.map { URL(filePath: $0.folder) } }
    public var repeats: Bool { kind == .rotation && model.status == .interrupted }

    /// Whether the filled button may be pressed.
    public var ready: Bool {
        guard !working, !over else { return false }
        switch page {
        case .about: return blocked == nil && (kind != .startOver || understood)
        case .credential: return blocked == nil && !entry.text.isEmpty
        case .file: return blocked == nil && (kind == .importing || (file != nil || kind == .rescue) && !entry.text.isEmpty)
        case .found: return kind != .importing || preview?.items ?? 0 > 0
        case .words: return own == nil ? !words.isEmpty : strong && !isSameAsNow
        case .typeCode, .typeWords: return !typed.isEmpty
        case .last: return !tooSoon
        case .allow, .code, .done: return true
        }
    }

    // MARK: Going on

    /// The filled button, wherever it only goes on inside the job.
    public func next() async {
        guard ready else { return }
        (problem, away) = (nil, false)
        switch page {
        case .about: await go(kind == .rotation ? .credential : kind == .firstRun && model.phase != .new ? .allow : .words)
        case .credential: await prepare()
        case .file: await readBackup()
        case .found: if kind == .importing { await commit() } else { await go(.words) }
        case .code: await go(.typeCode)
        case .typeCode:
            if let at = Self.wrongGroup(in: typed, of: code) {
                let where_ = at == 0 ? "最初の「VLT1」" : "\(at)番"
                return fail(Trouble("紙と違います", "\(where_)を確かめてください。まだ何も変わっていません。"))
            }
            typedCode = typed
            if kind == .recovery { await commit() } else { await go(.words) }
        case .words: await go(.typeWords)
        case .typeWords:
            if typed != password {
                if own == nil, Self.letters(typed) == Self.letters(password) {
                    return fail(Trouble("つなぎ方が違います", "6語は合っています。語の間は「-」でつなぎ、小文字で、空白を入れずに入力してください。"))
                }
                let slip = own == nil ? "\(Self.wrongWord(in: typed, of: words))語目を確かめてください。" : "入力した文字が違います。"
                return fail(Trouble("紙と違います", slip + "紙の方が違うときは、「もう一度見る」で直せます。"))
            }
            if kind == .firstRun || kind == .startOver { await commit() } else { await go(.last) }
        case .last: await commit()
        case .allow, .done: break
        }
    }

    /// The one way back that each page has.
    public func back() async {
        guard !working else { return }
        away = false
        switch page {
        case .allow, .credential: await go(.about)
        case .words where kind == .firstRun: await go(.about)
        case .typeCode: await go(.code)
        case .typeWords: await go(.words)
        case .last: await go(.typeWords)
        default: break
        }
    }

    private func go(_ to: Page) async {
        problem = nil
        asking.forget()
        if to != page, to != .last { typed = "" }
        // On the first page it could be read. From here on it would seem to speak of the new paper.
        if kind == .firstRun, page == .about { model.notice = nil }
        page = !away ? to : to == .code ? .typeCode : to == .words ? .typeWords : to
        if to == .last { wait() }
        if model.job === self { model.paper(onPaper) }
        if to == .words, words.isEmpty { await suggest() }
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

    /// The background part answers, and there is no vault yet.
    func allowed() {
        if restores { model.begin(.restore) } else { Task { await go(.words) } }
    }
    /// On the first page of all: there may be a backup already.
    public func restoreInstead() async {
        if model.phase == .new { return model.begin(.restore) }
        restores = true
        await go(.allow)
    }
    public func startInstead() async {
        restores = false
        await next()
    }

    public func stop() {
        guard !working else { return }
        model.end(self)
    }

    /// Nobody looks at it any more. What was being copied is one press away.
    func putAway() {
        away = true
        (typed, entry.text) = ("", "")
        switch page {
        case .code: page = .typeCode
        case .words:
            if !working, !ready { own = nil }
            page = .typeWords
        default: break
        }
    }

    /// After a lock. Whatever still holds this job, a panel that is open for one, finds nothing in it.
    func drop() {
        guard page != .allow else { return } // goes on when the agent is there, and holds nothing
        over = true
        asking.forget()
        (entry, credential, typed, typedCode, code, words, own) = (Entry(), nil, "", "", "", [], nil)
        (checkedFile, vault) = (nil, nil)
    }

    /// What the owner has to know if a lock ends this job here.
    func whatIsLeft(because why: String, nothingYet: Bool) -> String? {
        let export = "書き出したファイルは、まだ残っています。暗号化されていないので、消してください。"
        if kind == .importing {
            switch page {
            case .done: return export
            case .found where committing: return "取り込みが終わったか確認できません。もう一度取り込む前に、開いて中身を見てください。" + export
            case .found: return "\(why)、取り込みをやめました。何も取り込んでいません。" + export
            default: return nil
            }
        }
        // What was already under way tells its own end.
        guard onPaper, !committing else { return nil }
        return "\(why)、途中の作業をやめました。さっき書いた紙は使えません。" + (nothingYet ? "" : "前の紙は使えます。")
    }

    // MARK: The new password

    public func suggest() async {
        await attempt({ Trouble("6語の案を作れませんでした", AppModel.describe($0)) }) { [self] in
            words = try await model.suggestWords()
            own = nil
        }
    }

    private func judge() {
        strong = false
        guard let asked = own, !asked.isEmpty else { return }
        Task {
            let good = (try? await model.isStrong(asked)) ?? false
            if own == asked { strong = good }
        }
    }

    /// The first word that differs, counted from 1. Words are not split off at "-": some have one inside.
    static func wrongWord(in typed: String, of words: [String]) -> Int {
        var rest = typed[...]
        for (i, word) in words.enumerated() {
            let last = i == words.count - 1
            guard rest.hasPrefix(word), last ? rest == word : rest.dropFirst(word.count).first == "-" else { return i + 1 }
            rest = rest.dropFirst(word.count + 1)
        }
        return words.count
    }

    /// Without what joins the words, which is right or wrong in one way for all of them.
    private static func letters(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).filter { $0.isASCII && $0.isLetter }
    }

    /// The groups after the first one, "VLT1".
    public nonisolated static func groups(of code: String) -> [String] { code.split(separator: "-").dropFirst().map(String.init) }

    /// The first group that differs, 0 for "VLT1", or nil. Read as the vault reads it: hyphens, spaces and
    /// small letters do not count, and nor do letters that look like digits.
    static func wrongGroup(in typed: String, of code: String) -> Int? {
        func plain(_ s: String) -> [Character] {
            s.filter { !"- \r\n".contains($0) }.uppercased().map { $0 == "O" ? "0" : $0 == "I" || $0 == "L" ? "1" : $0 }
        }
        let (a, b) = (plain(typed), plain(code))
        guard a != b else { return nil }
        let same = zip(a, b).prefix { $0 == $1 }.count
        let last = groups(of: code).count
        return same < 4 ? 0 : min((same - 4) / 5 + 1, last)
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
    private func open(_ title: String, _ detail: String, _ work: (Credential) async throws -> Void) async {
        let (given, code) = (entry.credential, entry.usesCode)
        await attempt({ error in
            switch error as? Failure {
            case .unlockFailed: Trouble(title, (code ? "復旧コード" : "パスワード") + detail)
            case .notFound where file != nil: Trouble(title, "ファイルが見つかりません。もう一度選んでください")
            case .codeMistyped: Trouble(title, "復旧コードの打ち間違いです。もう一度、紙と見比べてください")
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
        await open("確かめられませんでした", "が違うか、保管庫が壊れています。何も変わっていません。紙と1文字ずつ見比べてください。") {
            code = kind == .recovery ? try await model.prepareRecovery($0) : try await model.prepareRotation($0)
        }
        if problem == nil { await go(.code) }
    }

    private func readBackup() async {
        guard let file else { return }
        await open("ファイルを開けませんでした", "が違うか、ファイルが壊れています。" + (model.phase == .new ? "" : "今の保管庫には影響ありません。")) {
            let open = try FileHandle.chosen(file)
            report = kind == .verify ? try await model.verifyBackup(open, $0) : try await model.checkBackup(open, $0)
            if kind == .restore { checkedFile = open }
        }
        if problem == nil { await go(kind == .verify ? .done : .found) }
    }

    /// Reads a vault that was stopped, and changes nothing. Then this job takes the window.
    public func examine(_ v: Rescuable) async {
        guard kind == .rescue, page == .file, ready else { return }
        await open("中身を調べられませんでした", "が違うか、中身が壊れています。何も変わっていません。" + (entry.usesCode ? "パスワードでも試せます。" : "復旧コードでも試せます。")) {
            found = try await model.examine(v, $0)
        }
        guard problem == nil else { return }
        (vault, page) = (v, .found)
        model.take(self)
    }

    /// Under a name that the owner has just chosen.
    public func backUp(to place: URL) async {
        guard kind == .backup, ready else { return }
        await open("バックアップを作れませんでした", "が違うか、保管庫が壊れています。ファイルは残していません。") {
            report = try await model.backup(to: place, $0)
        }
        if problem == nil { file = place; await go(.done) } else if FileManager.default.fileExists(atPath: place.path(percentEncoded: false)) {
            fail(Trouble("同じ名前のファイルがあります", "上書きはしないので、別の名前にしてください"))
        }
    }

    public func readExport(_ chosen: URL) async {
        guard kind == .importing, page == .file, ready else { return }
        file = chosen
        await attempt({ error in
            error as? Failure == .notAnExport
                ? Trouble("読めないファイルです", "1Passwordで .1pux を選んで、もう一度書き出してください。何も取り込んでいません。")
                : Trouble("読めないファイルです", AppModel.describe(error))
        }) { preview = try await model.previewImport(chosen) }
        if problem == nil { await go(.found) }
    }

    // MARK: The step that changes something

    private func commit() async {
        let (now, new, code) = (credential, password, typedCode)
        model.notice = nil
        committing = true
        switch kind {
        case .firstRun:
            await attempt({ Trouble("保管庫を作れませんでした", AppModel.describe($0)) }) { try await model.create(password: new) }
        case .recovery:
            await attempt({ Trouble("登録できませんでした", AppModel.describe($0)) }) { try await model.confirmRecovery(typed: code) }
        case .rotation:
            await attempt({ Trouble("入れ替えていません", AppModel.describe($0)) }) { try await model.rotate(typed: code, newPassword: new) }
        case .rescue:
            await attempt({ Trouble("移せませんでした", AppModel.describe($0)) }) {
                guard let vault, let now else { throw Failure.badRequest }
                try await model.rescue(vault, now, newPassword: new)
            }
        case .restore:
            guard let file = checkedFile, let now else { break }
            // Giving up a vault that may still work is for the agent to ask about.
            if model.phase == .new {
                await attempt({ Trouble("復元できませんでした", AppModel.describe($0)) }) { try await model.restore(file, now, newPassword: new) }
            } else {
                await ask { try await $0.restore(file, now, newPassword: new, settingAside: true) }
            }
        case .startOver: await ask { try await $0.create(password: new, startingOver: true) }
        case .importing: await ask { [request] in try await $0.commitImport(request: request) }
        case .backup, .verify: break
        }
        committing = false
        // Which password counts now is told where the owner has to type it.
        if model.notice != nil { return model.end(self) }
        guard problem == nil, asking.outcome == .none else { return }
        if kind == .startOver { model.end(self) } else if kind != .rotation { await go(.done) }
    }

    private func ask(_ work: @escaping @MainActor (AppModel) async throws -> Void) async {
        await asking(refused: "取り消しました。何も変えていません") { [model] in
            try await work(model)
            return nil
        }
    }
}
