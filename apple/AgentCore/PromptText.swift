import Foundation
import GluonCore

/// What the owner reads before saying yes. macOS puts it into a sentence, in English "Gluon is trying to …", in
/// Japanese "…しようとしています".
/// Names come from items, so whoever wrote the item must not be able to write the question.
enum PromptText {
    static var unlock: String { L("unlock the vault") }
    static var cancelRotation: String { L("undo the change of keys that stopped halfway, asked for in Gluon’s window") }
    static var startOver: String { L("stop using the current vault and start with an empty one, asked for in Gluon’s window") }
    static var restore: String { L("stop using the current vault and restore a backup, asked for in Gluon’s window") }
    static func rules(_ old: Rules, _ new: Rules) -> String {
        var what = [String]()
        if new.idleMinutes > old.idleMinutes { what.append(L("lock after \(new.idleMinutes) minutes without use instead of \(old.idleMinutes)")) }
        if new.touch, !old.touch { what.append(L("allow opening by Touch ID")) }
        if old.asks, !new.asks { what.append(L("allow showing and copying everything in the open vault without asking each time")) }
        return L("\(what.listed), asked for in Gluon’s window")
    }

    static var startSync: String { L("send the encrypted contents of the vault to the sync server from now on, so that you can add other devices, asked for in Gluon’s window") }
    /// The digits are what the owner compares, so they come first.
    static func admit(_ digits: String) -> String {
        L("add the device that shows the digits \(spaced(digits)) and give it everything in the vault, asked for in Gluon’s window")
    }
    static func join(_ digits: String) -> String {
        L("share this Mac’s vault with the device that shows the digits \(spaced(digits)), and take in what it has, asked for in Gluon’s window")
    }
    static var showSecretKey: String { L("show the Secret Key, asked for in Gluon’s window") }
    static var enter: String { L("share this Mac’s vault with your devices that belong to the Secret Key, and take in what they have, asked for in Gluon’s window") }
    private static func spaced(_ digits: String) -> String { "\(digits.prefix(3)) \(digits.dropFirst(3))" }
    static func removeDevice(_ id: Data) -> String {
        L("remove the device \(id.prefix(4).map { String(format: "%02X", $0) }.joined()), which then gets nothing new but keeps what it has, asked for in Gluon’s window")
    }
    /// The owner compares the digits, and gives the name.
    static func keep(_ name: String, _ digits: String) -> String {
        L("know the person whose device shows the digits \(spaced(digits)) as “\(clean(name))”, so that you can share single items with each other, asked for in Gluon’s window")
    }
    static func share(_ i: Item, with name: String, _ role: Sharing.Role, programs: Bool) -> String {
        switch (role == .changes, programs) {
        case (false, false): L("give \(self.name(i)) to “\(clean(name))”, who can then see all of it, asked for in Gluon’s window")
        case (true, false): L("give \(self.name(i)) to “\(clean(name))”, who can then see all of it and change it, asked for in Gluon’s window")
        case (false, true): L("give \(self.name(i)) to “\(clean(name))”, who can then see all of it and let programs use it, asked for in Gluon’s window")
        case (true, true): L("give \(self.name(i)) to “\(clean(name))”, who can then see all of it, change it and let programs use it, asked for in Gluon’s window")
        }
    }
    /// The names, as far as there is room. None is left out without a word.
    static func shareMany(_ titles: [String], with name: String, _ role: Sharing.Role, programs: Bool) -> String {
        let some = titles.prefix(3).map { $0.isEmpty ? L("an item") : item($0) }, rest = titles.count - some.count
        let what = rest > 0 ? L("\(some.joined(separator: ", ")) and \(rest) more") : some.joined(separator: ", ")
        return switch (role == .changes, programs) {
        case (false, false): L("give \(titles.count) items to “\(clean(name))”, who can then see all that is in them: \(what). Asked for in Gluon’s window")
        case (true, false): L("give \(titles.count) items to “\(clean(name))”, who can then see all that is in them and change it: \(what). Asked for in Gluon’s window")
        case (false, true): L("give \(titles.count) items to “\(clean(name))”, who can then see all that is in them and let programs use it: \(what). Asked for in Gluon’s window")
        case (true, true): L("give \(titles.count) items to “\(clean(name))”, who can then see all that is in them, change it and let programs use it: \(what). Asked for in Gluon’s window")
        }
    }
    static func follow(_ i: Item) -> String {
        L("replace \(name(i)) with the version of the person who shares it, and give up what was changed on this Mac, asked for in Gluon’s window")
    }
    static func chooseVersion(_ title: String, here: Bool) -> String {
        let name = title.isEmpty ? L("an item") : item(title)
        return here
            ? L("keep the version of \(name) that is on this Mac, on all devices, asked for in Gluon’s window")
            : L("replace \(name) by the version you chose, on all devices, asked for in Gluon’s window")
    }
    static var trustDevices: String { L("go on syncing with the devices in the list, asked for in Gluon’s window") }

    static func reveal(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String { L("show \(try value(i, part, index)) of \(name(i)), asked for in Gluon’s window") }
    static func copy(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String { L("copy \(try value(i, part, index)) of \(name(i)), asked for in Gluon’s window") }
    static func delete(_ i: Item) -> String {
        // Often the only way into that account.
        let lost = [(i.passkeys.count, L("\(i.passkeys.count) passkeys")), (i.rules.count, L("\(i.rules.count) automatic rules"))].filter { $0.0 > 0 }.map { $0.1 }
        return lost.isEmpty ? L("delete \(name(i)), asked for in Gluon’s window") : L("delete \(name(i)) together with \(lost.joined(separator: L(" and "))), asked for in Gluon’s window")
    }
    static func saveFile(_ i: Item) -> String { L("save a file of \(name(i)) outside the vault, where it is not encrypted, asked for in Gluon’s window") }
    static func removeFile(_ i: Item) -> String { L("delete a file of \(name(i)) for good, asked for in Gluon’s window") }
    static var emptyTrash: String { L("delete everything in the trash for good, asked for in Gluon’s window") }
    static func forgetEarlier(_ i: Item) -> String { L("delete what was there before in \(name(i)), asked for in Gluon’s window") }
    /// All of the rule, because nobody is asked again until it ends. The days as text: only the times decide
    /// between one and many.
    static func allow(_ i: Item, _ r: Rule) throws -> String {
        let what: String
        switch r.allows {
        case .signGit:
            guard i.publicKey != nil else { throw Failure.badKey }
            what = L("any program to make every kind of Git signature (commits, tags, signed pushes and more) in any repository")
        case .http(let h):
            guard i.kind == .token || i.kind == .login, i.hasSecret else { throw Failure.badCredential }
            what = L("any program to send \(methods(h)) to \(address(h)) with \(auth(i, h)) (at most \(h.maxBody) bytes of content)")
        }
        return L("save the rule “\(clean(r.name))” of \(name(i)), which allows \(what), without asking, for \(String(Rule.days)) days, up to \(r.perHour) times an hour, asked for in Gluon’s window")
    }
    // Never shortened: the vault takes only short ones in plain letters.
    private static func address(_ h: Rule.Http) -> String {
        let all = "https://\(h.host)\(h.port == 443 ? "" : ":\(h.port)")\(h.path)"
        return h.path.hasSuffix("/*") ? L("“\(all)” (and every path below it)") : L("“\(all)”")
    }
    private static func methods(_ h: Rule.Http) -> String {
        Rule.Http.Method.allCases.filter(h.methods.contains).map(\.rawValue).joined(separator: L(" or "))
    }
    private static func auth(_ i: Item, _ h: Rule.Http) -> String {
        switch h.auth {
        case .bearer: L("\(secret(i)) as a Bearer token")
        case .basic: L("the user name and \(secret(i)) as Basic authentication")
        case .header(let name): L("\(secret(i)) in the header “\(name)”")
        }
    }

    /// What is given away comes first. Who asks comes last, because anybody can choose those names.
    static func read(_ i: Item, _ part: UInt64, _ index: UInt64, for c: CallerChain) throws -> String {
        let what = try readable(i, part, index)
        return L("hand \(what) of \(name(i)) to a program in the terminal as plain text, asked for by the vlt command (started by \(callers(c)); these names are not verified)")
    }
    /// Nobody has looked into the vault yet, so the names are those that were asked for. The vault gives only
    /// what is named exactly so, and what could look like something else is not asked about.
    static func readLocked(_ reference: String, for c: CallerChain) throws -> String {
        let parts = reference.components(separatedBy: "/")
        guard parts.count == 5, parts[0] == "op:", parts[1].isEmpty, parts[3...].allSatisfy({ !$0.isEmpty && clean($0) == $0 }) else { throw Failure.notFound }
        return L("open the locked vault once and hand the field “\(parts[4])” of the item “\(parts[3])” to a program in the terminal as plain text, asked for by the vlt command (started by \(callers(c)); these names are not verified)")
    }
    static func pair(_ name: String) -> String {
        L("add “\(clean(name))” as the phone that can answer when the vlt command asks (it can allow one request at a time, even while this Mac is locked), asked for in Gluon’s window")
    }
    private static func callers(_ c: CallerChain) -> String {
        // The first one is `vlt` itself.
        let names = c.programs.dropFirst().map(clean).map { L("“\($0.count > 20 ? $0.prefix(19) + "…" : $0)”") }
        return names.isEmpty ? L("an unknown program") : names.joined(separator: L(", which was started by "))
    }
    private static func readable(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String { part == 5 ? username(i) : try value(i, part, index) }
    /// For the record of what was used.
    static func field(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String { L("\(try readable(i, part, index)) of \(item(i.title))") }
    static func item(_ title: String) -> String { L("“\(clean(title))”") }
    static func commitImport(_ n: Int) -> String { L("bring in \(n) items from an exported file, asked for in Gluon’s window") }

    /// The page first: whatever else the text says, the owner must see where this goes. A saved address
    /// that is not the page's own is shown beside it.
    static func fill(_ c: Candidate, _ f: Filling, _ page: Page, from program: Program) -> String {
        let what = f.wanted == .password && c.username.isEmpty ? L("the password") : wanted(f)
        if page.suggested {
            return L("fill in the current page with \(what) of \(named(c.title, c.username)), saved for \(shown(c.saved)) and chosen from the suggestions of macOS in \(browser(program)) (macOS checked which page it is; Gluon does not know it)")
        }
        // Nothing ties these to a page, so this is the only place where the owner can see that it is the right one.
        if f.wanted.isOfNoSite { return L("fill in the page \(place(page)) in \(browser(program)) with \(what) of \(named(c.title, ""))") }
        if c.saved == page.origin { return L("fill in the page \(place(page)) in \(browser(program)) with \(what) of \(named(c.title, c.username))") }
        return L("fill in the page \(place(page)) in \(browser(program)) with \(what) of \(named(c.title, c.username)), which was saved for \(shown(c.saved))")
    }
    /// The names are still locked away, so only one item, saved for just this page, may follow without
    /// another question. At a page that is not fully known, none may.
    static func unlock(for f: Filling, _ page: Page, from program: Program) -> String {
        if page.suggested {
            return L("unlock the vault to fill in \(wanted(f)) for \(shown(page.origin)), chosen from the suggestions of macOS in \(browser(program)) (you will be asked once more)")
        }
        if f.wanted.isOfNoSite { return L("unlock the vault to fill in the page \(place(page)) in \(browser(program)) with \(some(f)) (you will be asked once more)") }
        return page.addressKnown
            ? L("unlock the vault to fill in the page \(place(page)) in \(browser(program)) with \(wanted(f)) (if exactly one item fits, it is filled in right away)")
            : L("unlock the vault to fill in the page \(place(page)) in \(browser(program)) with \(wanted(f))")
    }
    static func choose(_ f: Filling, _ page: Page, from program: Program) -> String {
        L("Choose \(some(f)) to fill in on the page \(place(page)) in \(browser(program))")
    }
    static func choice(_ c: Candidate, _ page: Page) -> String {
        if c.saved.isEmpty { return named(c.title, "") }
        return c.saved == page.origin ? named(c.title, c.username) : L("\(named(c.title, c.username)), for \(shown(c.saved))")
    }

    static func unlock(toSaveFor page: Page, in p: Program) -> String {
        L("unlock the vault to save a password for the page \(place(page)) in \(browser(p)) (you will be asked once more)")
    }
    static func save(_ s: Saving, _ page: Page, in p: Program) -> String {
        s.username.isEmpty
            ? L("save the password typed on the page \(place(page)) in \(browser(p)) as a new item, without a user name")
            : L("save the password typed on the page \(place(page)) in \(browser(p)) as a new item, with the user name “\(clean(s.username))”")
    }
    static func replace(_ i: Item, _ c: Candidate, _ page: Page, in p: Program) -> String {
        var also = [L("the one from before stays in the item")]
        if c.saved != page.origin { also.append(L("saved for \(shown(c.saved))")) }
        if !i.rules.isEmpty { also.append(L("stop \(i.rules.count) automatic rules")) }
        return L("replace the password of \(named(c.title, c.username)) with the one typed on the page \(place(page)) in \(browser(p)) (\(also.listed))")
    }
    static func chooseToReplace(_ page: Page, in p: Program) -> String { L("Choose whose password was typed on the page \(place(page)) in \(browser(p))") }

    static func unlock(for l: PasskeyLogin) -> String {
        L("unlock the vault to sign in to \(shown(l.site)) with a passkey, asked for by a browser or another app through macOS AutoFill (you will be asked once more)")
    }
    static func unlock(for n: PasskeyRegistration) -> String {
        L("unlock the vault to make a passkey for \(shown(n.site)), asked for by a browser or another app through macOS AutoFill (you will be asked once more)")
    }
    static func signIn(_ k: PasskeyFound, _ l: PasskeyLogin) -> String {
        L("sign in to \(shown(l.site)) with the passkey of \(named(k.title, k.user)), asked for by a browser or another app through macOS AutoFill")
    }
    // macOS does not tell the extension which app called it. Chrome too gets its passkeys this way.
    static func create(_ n: PasskeyRegistration, _ plan: PasskeyPlan) -> String {
        let account = n.userName.isEmpty ? L("an account without a name") : L("the user name “\(clean(n.userName))”")
        return switch plan {
        case .new: L("make a passkey at \(shown(n.site)) for \(account) and save it as a new item, asked for by a browser or another app through macOS AutoFill")
        case .again(let c): L("register a passkey at \(shown(n.site)) for \(account) by using the one that was saved in \(named(c.title, c.username)) a moment ago again, with the same key, asked for by a browser or another app through macOS AutoFill")
        case .excluded(let c): L("make no passkey at \(shown(n.site)) for \(account) and tell the site that \(named(c.title, c.username)) already has one for it, asked for by a browser or another app through macOS AutoFill")
        }
    }

    private static func wanted(_ f: Filling) -> String {
        switch f.wanted {
        case .password: L("the user name and password")
        case .code: L("the one-time code")
        case .card: L("the number, expiry date, security code and name")
        case .address: L("the name, address, phone number and email address")
        }
    }
    /// Before it is known which one.
    private static func some(_ f: Filling) -> String {
        switch f.wanted {
        case .password, .code: wanted(f)
        case .card: L("a card")
        case .address: L("an address")
        }
    }
    static func place(_ p: Page) -> String {
        if let outer = p.outer { return L("\(shown(p.origin)) (in a frame on the page of \(shown(outer)))") }
        return p.addressKnown ? shown(p.origin) : L("\(shown(p.origin)) (whether it is https, and its port, are not known)")
    }
    private static func browser(_ p: Program) -> String {
        switch p {
        case .chromeHost: "Chrome"
        case .safari: "Safari"
        default: L("Safari or another app")
        }
    }

    static func edit(_ i: Item, _ patch: Message) throws -> String {
        var what = [String]()
        func given(_ at: Int) throws -> Bool { try patch.list(at).count > 0 }
        func text(_ at: Int) throws -> String {
            guard case .text(let t) = try patch.list(at).value(0) else { throw BadMessage() }
            return clean(t)
        }
        if try given(0) { what.append(L("name to “\(try text(0))”")) }
        if try given(1) { what.append([.card, .address].contains(i.kind) ? L("\(username(i)) to “\(try text(1))”") : L("user name to “\(try text(1))”")) }
        if try given(2) { what.append(secret(i)) }
        if try given(3) { what.append(L("one-time code setup")) }
        if try given(5) { what.append(L("the notes")) }
        if try given(6) { what.append(L("extra fields")) }
        let removed = try patch.list(7)
        if removed.count > 0 {
            let keys = try (0..<removed.count).map { try removed.number($0) }.map { n -> Item.Passkey in
                guard let at = Int(exactly: n), i.passkeys.indices.contains(at) else { throw Failure.notFound }
                return i.passkeys[at]
            }
            what.append(L("remove passkeys: \(short(keys.map { L("“\(clean($0.user))” at \(shown($0.site))") }, 3))"))
        }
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
            if !added.isEmpty { what.append(L("add sites: \(places.listed)")) }
            if !gone.isEmpty { what.append(L("remove sites: \(short(gone.map { host($0) ?? L("an unreadable address") }, 3))")) }
            if added.isEmpty && gone.isEmpty { what.append(L("order of the sites")) }
        }
        guard !what.isEmpty else { throw BadMessage() }
        if !i.rules.isEmpty { what.append(L("stop \(i.rules.count) automatic rules")) }
        return L("change \(name(i)) (\(what.listed)), asked for in Gluon’s window")
    }

    private static func value(_ i: Item, _ part: UInt64, _ index: UInt64) throws -> String {
        switch part {
        case 1: secret(i)
        case 2: L("the notes")
        case 3:
            if let at = Int(exactly: index), i.fields.indices.contains(at) {
                L("extra field number \(at + 1), “\(clean(i.kind.part(named: i.fields[at].name)?.label ?? i.fields[at].name))”") // two may have the same name
            } else { throw Failure.notFound }
        case 4: L("the one-time code")
        case 6: L("an earlier password")
        case 7: L("what was there before")
        default: throw BadMessage()
        }
    }
    private static func secret(_ i: Item) -> String {
        switch i.kind {
        case .login: L("the password")
        case .sshKey: L("the SSH key")
        case .card: L("the card number")
        case .note, .token, .address: L("the secret value")
        }
    }
    private static func username(_ i: Item) -> String {
        switch i.kind {
        case .card: L("the name on the card")
        case .address: L("the full name")
        case .login, .note, .token, .sshKey: L("the user name")
        }
    }

    private static func name(_ i: Item) -> String {
        if i.damaged { return L("an item that cannot be read") }
        let places = i.sites.compactMap(host)
        let name = named(i.title, [.card, .address].contains(i.kind) ? "" : i.username)
        return places.isEmpty ? name : L("\(name) at \(short(places, 1))")
    }
    private static func named(_ title: String, _ username: String) -> String {
        username.isEmpty ? L("“\(clean(title))”") : L("“\(clean(title))” (user name “\(clean(username))”)")
    }

    private static func short(_ all: [String], _ shown: Int) -> String {
        let some = Array(all.prefix(shown)).listed
        return all.count > shown ? L("\(some) (and \(all.count - shown) more)") : some
    }

    /// Read by the same code that later compares it with a page, in the form that is sent over the
    /// network, so that a letter that only looks like another one shows. Nil if it can match no page.
    static func host(_ s: Site) -> String? {
        guard let reply = try? RustVault().call(0, .siteOrigin, .of(.text(s.url))),
              case .text(let origin)? = try? Message(reply).list(0).value(0) else { return nil }
        return s.wholeSite ? L("\(shown(origin)) (the whole site)") : shown(origin)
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
            let safe: Unicode.Scalar = switch u { case "「": "『"; case "」": "』"; case "“": "‘"; case "”": "’"; default: u }
            text.append(safe)
        }
        return text.count > 60 ? String(String.UnicodeScalarView(text.prefix(59))) + "…" : String(text)
    }
}
