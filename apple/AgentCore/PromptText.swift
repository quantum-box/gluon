import Foundation
import GluonCore

/// What the owner reads before saying yes. macOS puts it into a sentence like "…しようとしています".
/// Names come from items, so whoever wrote the item must not be able to write the question.
enum PromptText {
    static let unlock = "保管庫のロックを解除"
    static let cancelRotation = "\(from)、途中で止まった鍵の入れ替えを取り消し"
    static let startOver = "\(from)、今の保管庫の使用をやめて、空の保管庫で開始"
    static let restore = "\(from)、今の保管庫の使用をやめて、バックアップから復元"
    private static let from = "Gluonの画面から"
    static func rules(_ old: Rules, _ new: Rules) -> String {
        var what = [String]()
        if new.idleMinutes > old.idleMinutes { what.append("使わないときのロックを\(old.idleMinutes)分から\(new.idleMinutes)分に変更") }
        if new.touch, !old.touch { what.append("Touch IDで開くことを許可") }
        return "\(from)、" + what.joined(separator: "、")
    }

    static func reveal(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String { "\(from)、\(name(i))の\(try value(i, part, index))を表示" }
    static func copy(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String { "\(from)、\(name(i))の\(try value(i, part, index))をコピー" }
    static func delete(_ i: Item) -> String { "\(from)、\(name(i))を削除" }
    static func commitImport(_ n: Int) -> String { "\(from)、1Passwordの\(n)件を取り込み" }

    /// The page first: whatever else the text says, the owner must see where this goes. A saved address
    /// that is not the page's own is shown beside it.
    static func fill(_ c: Candidate, _ f: Filling, _ page: Page, from program: Program) -> String {
        let saved = c.saved == page.origin ? "" : "\(shown(c.saved))用に保存した"
        let what = f.wanted == .password && c.username.isEmpty ? "パスワード" : wanted(f)
        return "\(browser(program))から、\(place(page))のページに、\(saved)\(named(c.title, c.username))の\(what)を入力"
    }
    /// The names are still locked away, so only one item, saved for just this page, may follow without
    /// another question. At a page that is not fully known, none may.
    static func unlock(for f: Filling, _ page: Page, from program: Program) -> String {
        "\(browser(program))から、\(place(page))のページに\(wanted(f))を入力するため、保管庫のロックを解除" + (page.addressKnown ? "（合う項目が1つなら、そのまま入力）" : "")
    }
    static func choose(_ f: Filling, _ page: Page, from program: Program) -> String {
        "\(browser(program))から、\(place(page))のページに入力する\(wanted(f))を選んでください"
    }
    static func choice(_ c: Candidate, _ page: Page) -> String {
        named(c.title, c.username) + (c.saved == page.origin ? "" : "、\(shown(c.saved))用")
    }
    private static func wanted(_ f: Filling) -> String { f.wanted == .password ? "ユーザー名とパスワード" : "ワンタイムコード" }
    private static func place(_ p: Page) -> String { shown(p.origin) + (p.addressKnown ? "" : "（httpsかどうかと、ポート番号は不明）") }
    private static func browser(_ p: Program) -> String {
        // macOS does not tell the extension which app called it.
        p == .chromeHost ? "Chrome" : "Safariなどの自動入力"
    }

    static func edit(_ i: Item, _ patch: Message) throws -> String {
        var what = [String]()
        func given(_ at: Int) throws -> Bool { try patch.list(at).count > 0 }
        func text(_ at: Int) throws -> String {
            guard case .text(let t) = try patch.list(at).value(0) else { throw BadMessage() }
            return clean(t)
        }
        if try given(0) { what.append("名前を「\(try text(0))」に") }
        if try given(1) { what.append("ユーザー名を「\(try text(1))」に") }
        if try given(2) { what.append(secret(i)) }
        if try given(3) { what.append("ワンタイムコードの設定") }
        if try given(5) { what.append("メモ") }
        if try given(6) { what.append("追加の欄") }
        if try patch.list(7).count > 0 { what.append("パスキー") }
        if try given(4) {
            var sites = try Parts(try patch.list(4).value(0))
            var new = [Site]()
            while !sites.isEmpty {
                var s = try Parts(try sites.next(), 2)
                new.append(Site(url: try s.text(), wholeSite: try s.flag()))
            }
            // What is added comes first: that is where the secret could go from now on.
            let (added, gone) = (new.filter { !i.sites.contains($0) }, i.sites.filter { !new.contains($0) })
            // Each one must be read, so none may hide behind a number.
            guard added.count <= 3 else { throw Failure.tooManySites }
            let places = added.compactMap(host)
            guard places.count == added.count else { throw Failure.badSite }
            if !added.isEmpty { what.append("サイトに追加: \(places.joined(separator: "、"))") }
            if !gone.isEmpty { what.append("サイトから削除: \(short(gone.map { host($0) ?? "読めないアドレス" }, 3))") }
            if added.isEmpty && gone.isEmpty { what.append("サイトの順番") }
        }
        guard !what.isEmpty else { throw BadMessage() }
        return "\(from)、\(name(i))を変更（\(what.joined(separator: "、"))）"
    }

    private static func value(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String {
        switch part {
        case 1: secret(i)
        case 2: "メモ"
        case 3:
            if let at = Int(exactly: index), i.fields.indices.contains(at) {
                "\(at + 1)番目の追加の欄「\(clean(i.fields[at].name))」" // two may have the same name
            } else { throw Failure.notFound }
        case 4: "ワンタイムコード"
        default: throw BadMessage()
        }
    }
    private static func secret(_ i: Item) -> String { i.kind == .login ? "パスワード" : i.kind == .sshKey ? "SSH鍵" : "秘密の値" }

    private static func name(_ i: Item) -> String {
        if i.damaged { return "読めない項目" }
        let places = i.sites.compactMap(host)
        return (places.isEmpty ? "" : short(places, 1) + "の") + named(i.title, i.username)
    }
    private static func named(_ title: String, _ username: String) -> String {
        "「\(clean(title))」" + (username.isEmpty ? "" : "（ユーザー名「\(clean(username))」）")
    }

    private static func short(_ all: [String], _ shown: Int) -> String {
        all.prefix(shown).joined(separator: "、") + (all.count > shown ? "（ほか\(all.count - shown)件）" : "")
    }

    /// Read by the same code that later compares it with a page, in the form that is sent over the
    /// network, so that a letter that only looks like another one shows. Nil if it can match no page.
    static func host(_ s: Site) -> String? {
        guard let reply = try? RustVault().call(0, .siteOrigin, .of(.text(s.url))),
              case .text(let origin)? = try? Message(reply).list(0).value(0) else { return nil }
        return shown(origin) + (s.wholeSite ? "（サイト全体）" : "")
    }
    private static func shown(_ origin: String) -> String {
        let h = origin.hasPrefix("https://") ? String(origin.dropFirst(8)) : origin
        // The end says whose site it is.
        return h.count > 60 ? "…" + h.suffix(59) : h
    }

    static func clean(_ title: String) -> String {
        let bad: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate]
        var text = String.UnicodeScalarView()
        for u in title.unicodeScalars where !bad.contains(u.properties.generalCategory) {
            // Quotes of ours inside the name would look like its end.
            text.append(u == "「" ? "『" : u == "」" ? "』" : u)
        }
        return text.count > 60 ? String(String.UnicodeScalarView(text.prefix(59))) + "…" : String(text)
    }
}
