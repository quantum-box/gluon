import Foundation

// What is said of an item. Also on the phone.

public extension Item {
    /// For showing. What cannot be seen is left out, as in the agent's questions, or a row would be empty or
    /// read backwards. What is stored stays as it is.
    var name: String { damaged ? L("Item That Cannot Be Read") : title.isBlank ? L("No Name") : title.visible }
    /// Inside a sentence, which must end where everybody can read it.
    var shortName: String { name.short(60) }
    var onlyPasskey: Bool { kind == .login && !hasSecret && !hasCode && !passkeys.isEmpty }

    func has(_ part: SecretPart) -> Bool {
        switch part {
        case .secret: hasSecret
        case .notes: hasNotes
        case .field(let i): fields.indices.contains(i)
        case .earlier(let i): shelf.earlier.indices.contains(i)
        case .replaced(let i): shelf.replaced.indices.contains(i)
        }
    }

    func name(of part: SecretPart) -> String {
        switch part {
        case .secret: kind.secretName
        case .notes: L("Notes")
        case .field(let i): fields.indices.contains(i) && !fields[i].name.isBlank ? kind.part(named: fields[i].name)?.label ?? fields[i].name.visible : L("Extra Field")
        case .earlier: L("Earlier Password")
        case .replaced(let i): shelf.replaced.indices.contains(i) ? name(of: shelf.replaced[i]) : L("Extra Field")
        }
    }
    private func name(of r: Shelf.Replaced) -> String {
        switch r.what {
        case .username: kind.usernameName
        case .notes: L("Notes")
        case .field: r.name.isBlank ? L("Extra Field") : kind.part(named: r.name)?.label ?? r.name.visible
        }
    }
    /// When it was made and last changed here, as far as it is known.
    var dates: String? {
        func day(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }
        return switch (shelf.created, shelf.changed) {
        case (nil, nil): nil
        case (let c?, let n?) where c != n: L("Added \(day(c)), changed \(day(n))")
        case (let c?, _): L("Added \(day(c))")
        case (nil, let n?): L("Changed \(day(n))")
        }
    }
    /// How long it is still in the trash. At least one, because the vault empties it only when it opens.
    func daysLeftInTrash(_ now: Date = .now) -> Int? {
        shelf.trashed.map { max(1, Int(($0.addingTimeInterval(Double(Shelf.daysInTrash) * 86400).timeIntervalSince(now) / 86400).rounded(.up))) }
    }

    /// One sentence for a whole row.
    var spoken: String {
        if damaged { return L("Item that cannot be read, damaged") }
        return ([name, username.visible, kind.name].filter { !$0.isEmpty } + (hasCode ? [L("has a one-time code")] : []) + (passkeys.isEmpty ? [] : [L("has a passkey")]) + (shelf.favorite ? [L("favorite")] : [])).listed
    }

    /// Lists only what the item has.
    var lostByDeleting: String {
        if damaged { return L("It is not known which item this was. This cannot be undone.") }
        var all = [String]()
        if hasSecret { all.append(kind.secretName) }
        if hasCode { all.append(L("One-Time Code")) }
        if !passkeys.isEmpty { all.append(L("\(passkeys.count) passkeys")) }
        if !rules.isEmpty { all.append(L("\(rules.count) automatic rules")) }
        if !fields.isEmpty { all.append(L("\(fields.count) extra fields")) }
        if hasNotes { all.append(L("Notes")) }
        var text = sentences(all.isEmpty ? "" : L("This deletes: \(all.listed)."), L("This cannot be undone."))
        if !passkeys.isEmpty {
            let most = 5
            text += L("\n\nPasskeys that are deleted:") + passkeys.prefix(most).map { L("\n• \($0.spoken)") }.joined()
            if passkeys.count > most { text += L("\n• and \(passkeys.count - most) more") }
        }
        if kind == .login { text += L("\n\nYour account at the site is not deleted.") }
        if !passkeys.isEmpty { text = sentences(text, L("But if you have no other way to sign in, you will lose access to that account. First check that you can sign in another way.")) }
        return text
    }
    /// Beside the private half of an SSH key. Gluon uses one that it can only for git.
    var whoHoldsTheKey: String {
        publicKey == nil
            ? L("Whoever has this can sign in to your servers. What you register at a server is the public key, not this.")
            : L("Whoever has this can sign as you. If a server has the public key registered, they can sign in there too. What you give to others is the public key, not this.")
    }
    /// Before saving a change.
    var stopsByEditing: String? {
        rules.isEmpty ? nil : L("If you want to keep using a rule, allow it again after saving. These stop: \(sentences(rules.prefix(5).map { L("“\($0.name.visible.short(30))”") }) + (rules.count > 5 ? L(" and others") : "")).")
    }
}

public extension Item.Passkey {
    var spoken: String { L("\(site.visible) (\(user.isBlank ? L("no user name") : user.visible.short(60)))") }
}

public extension Kind {
    var secretName: String {
        switch self {
        case .login: L("Password")
        case .note, .address: L("Secret Value")
        case .token: L("Token")
        case .sshKey: L("Private Key")
        case .card: L("Card Number")
        }
    }
    /// What the vault calls the user name of every item.
    var usernameName: String {
        switch self {
        case .card: L("Name on Card")
        case .address: L("Full Name")
        case .login, .note, .token, .sshKey: L("User Name")
        }
    }
    /// Whether it is there for its secret. The others can have one, but mostly have none.
    var isForSecret: Bool { self != .note && self != .address }
    var hasNameOfItsOwn: Bool { [.login, .sshKey, .card, .address].contains(self) }

    /// A field with a meaning. The vault knows it by its name, which is that of HTML's autocomplete.
    struct Part: Equatable, Sendable {
        public let name: String
        public let label: String
        /// Not to be seen while it is typed.
        public var hidden = false
        /// Whether the editor has a place for it before there is one.
        public var offered = true
    }
    /// In the order of the editor.
    var parts: [Part] {
        switch self {
        case .login, .note, .token, .sshKey: []
        case .card: [Part(name: "cc-exp", label: L("Expiry Date")), Part(name: "cc-csc", label: L("Security Code"), hidden: true)]
        case .address: [
            Part(name: "name-kana", label: L("Name in Kana")),
            Part(name: "family-name", label: L("Family Name"), offered: false),
            Part(name: "given-name", label: L("Given Name"), offered: false),
            Part(name: "organization", label: L("Company")),
            Part(name: "postal-code", label: L("Postal Code")),
            Part(name: "address-level1", label: L("Prefecture or State")),
            Part(name: "address-level2", label: L("City")),
            Part(name: "address-line1", label: L("Street Address")),
            Part(name: "address-line2", label: L("Building and Room")),
            Part(name: "country", label: L("Country")),
            Part(name: "tel", label: L("Phone Number")),
            Part(name: "email", label: L("Email")),
        ]
        }
    }
    func part(named name: String) -> Part? { parts.first { $0.name == name } }
}

public extension String {
    /// Without characters that show nothing or turn the text around. The same ones as in the agent's questions.
    var visible: String {
        let bad: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate]
        return String(String.UnicodeScalarView(unicodeScalars.filter { !bad.contains($0.properties.generalCategory) }))
    }
    /// Nothing in it that anybody could see.
    var isBlank: Bool {
        visible.unicodeScalars.allSatisfy { $0.properties.isWhitespace || $0.properties.isDefaultIgnorableCodePoint || $0 == "\u{2800}" }
    }
    func short(_ most: Int) -> String {
        unicodeScalars.count > most ? String(String.UnicodeScalarView(unicodeScalars.prefix(most - 1))) + "…" : self
    }
}

public extension Site {
    /// For showing only. The vault alone decides where something may be filled in, so an address that could
    /// be read in two ways is shown as it was written.
    var parts: (host: String, path: String) {
        guard let u = link, let host = u.host(), url.allSatisfy(\.isASCII) else { return (url.visible, "") }
        let c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        let rest = (c?.percentEncodedPath ?? "") + (c?.percentEncodedQuery.map { "?" + $0 } ?? "") + (c?.percentEncodedFragment.map { "#" + $0 } ?? "")
        return ((isEncrypted ? "" : "http://") + host + (u.port.map { ":\($0)" } ?? ""), rest == "/" ? "" : rest)
    }
    /// What the browser may be given: nothing that could lead somewhere else than it seems to.
    var link: URL? {
        guard !url.contains(where: { $0 == "\\" || $0.isWhitespace || $0.isNewline }), let u = URL(string: url),
              ["http", "https"].contains(u.scheme?.lowercased()), u.host()?.isEmpty == false, u.user() == nil, u.password() == nil else { return nil }
        return u
    }
    var isEncrypted: Bool { link?.scheme?.lowercased() == "https" }
}
