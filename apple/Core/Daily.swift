import Foundation

/// What Return does for the selected item, and what its filled button says.
public enum MainAction: Equatable, Sendable {
    case copy(SecretPart), copyCode
    /// Is no secret, so the window puts it on the clipboard itself.
    case copyPublicKey
    case show(SecretPart)
}

/// The password that was copied last, while its code is what the owner needs next.
struct Copied: Equatable {
    let item: Data
    let until: Date
    /// Seen leaving for another app since, and coming back.
    var left = false, back = false
}

extension AppModel {
    static let kept = 60.0
    private static var next: String { L("The password was copied. Next is the code") }

    /// The one place that decides it.
    public var main: MainAction? {
        guard let item = selected, !item.damaged else { return nil }
        if item.kind == .note, item.hasNotes { return revealed[.notes] == nil ? .show(.notes) : .copy(.notes) }
        if item.hasCode, !item.hasSecret || codeIsNext { return .copyCode }
        if item.publicKey != nil { return .copyPublicKey }
        return item.hasSecret ? .copy(.secret) : nil
    }
    var codeIsNext: Bool { copied.map { $0.back && $0.item == selection && now() < $0.until } ?? false }

    /// The secret an item is kept for. Its row has only the eye, because a button already copies it.
    public var mainSecret: SecretPart? {
        guard let item = selected, !item.damaged else { return nil }
        return item.kind == .note && item.hasNotes ? .notes : item.hasSecret ? .secret : nil
    }

    /// Up and down through what is found, also from the search field.
    public func move(by step: Int) {
        let all = shown
        guard !all.isEmpty else { return }
        guard let at = all.firstIndex(where: { $0.id == selection }) else { return selection = all[0].id }
        selection = all[min(max(at + step, 0), all.count - 1)].id
    }

    /// Why nothing can be saved now, or nil.
    public var readOnly: String? {
        switch status {
        case .interrupted: L("The change of keys stopped halfway. The vault still has its old keys, and nothing can be saved.")
        case .unconfirmed: L("The record of the latest state could not be updated. You can read everything, but nothing can be saved.")
        case .normal, .replaced: nil
        }
    }

    public func doMain() async {
        switch main {
        case .copy(let part): await copyAsked(part)
        case .copyCode: await copyCodeAsked()
        case .show(let part): await showAsked(part)
        case .copyPublicKey, nil: break
        }
    }

    public func copyAsked(_ part: SecretPart) async {
        guard let item = selected, item.has(part) else { return }
        await asking(refused: L("Canceled. Nothing was copied")) { [self] in
            copied = nil
            try await copy(part)
            if part == .secret, item.hasCode, selection == item.id { remember(item.id) }
            return clearsSoon(L("Copied: \(item.name(of: part)). It is removed from the clipboard after 60 seconds"))
        }
    }

    public func copyCodeAsked() async {
        guard let item = selected, item.hasCode else { return }
        await asking(refused: L("Canceled. Nothing was copied")) { [self] in
            let left = try await copyCode()
            copied = nil
            if let left, left < 5 { return clearsSoon(L("The code expires very soon. If it does not work, copy it again")) }
            return clearsSoon(L("The code was copied. It is removed from the clipboard after 60 seconds"))
        }
    }

    public func showAsked(_ part: SecretPart) async {
        await asking(refused: L("Canceled. Nothing was shown")) { [self] in
            try await reveal(part)
            return nil
        }
    }

    public func showCodeAsked() async {
        await asking(refused: L("Canceled. Nothing was shown")) { [self] in
            try await revealCode()
            return nil
        }
    }

    public func toggleMainSecret() async {
        guard let part = mainSecret else { return }
        if revealed[part] == nil { await showAsked(part) } else { hide(part) }
    }

    /// Something that is no secret, so the window put it on the clipboard itself. The password is no longer there.
    public func plainCopied(_ name: String? = nil) {
        copied = nil
        if let name { asking.say(L("Copied: \(name)")) } else { asking.clearDone() }
    }

    /// Asks nothing: whoever wants a rule gone must not have to prove who they are first.
    public func stopAsked(_ rule: Rule, of item: Item) async {
        guard !stopping, !settling else { return }
        stopping = true
        let gone = await asking.quietly(about: L("The rule “\(rule.shortName)” may still work.")) { [self] in try await remove(rule, from: item) }
        stopping = false
        guard gone, selection == item.id else { return }
        asking.say(L("The rule “\(rule.shortName)” was stopped. It no longer works"))
        settling = true
        try? await Task.sleep(for: readingTime)
        settling = false
    }

    public func deleteAsked(_ item: Item) async {
        await asking(refused: L("Canceled. Nothing was changed")) { [self] in
            try await delete(item)
            return nil
        }
    }

    /// The owner went to another app. A question of ours takes the keyboard too, but leads nowhere.
    public func left() { if !isAsked { copied?.left = true } }
    public func cameBack() {
        guard copied?.left == true, copied?.back == false else { return }
        copied?.back = true
        if codeIsNext { asking.say(Self.next) }
    }

    private func remember(_ item: Data) {
        let new = Copied(item: item, until: now().addingTimeInterval(Self.kept))
        copied = new
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.kept))
            guard let self, self.copied?.item == new.item, self.copied?.until == new.until else { return }
            self.copied = nil
            self.asking.clear(Self.next)
        }
    }

    /// The sentence is over when the text is gone.
    private func clearsSoon(_ text: String) -> String {
        Task { [weak asking] in
            try? await Task.sleep(for: .seconds(Self.kept))
            asking?.clear(text)
        }
        return text
    }
}

// MARK: What is said of an item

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
        }
    }

    func name(of part: SecretPart) -> String {
        switch part {
        case .secret: kind.secretName
        case .notes: L("Notes")
        case .field(let i): fields.indices.contains(i) && !fields[i].name.isBlank ? fields[i].name.visible : L("Extra Field")
        }
    }

    /// One sentence for a whole row.
    var spoken: String {
        if damaged { return L("Item that cannot be read, damaged") }
        return ([name, username.visible, kind.name].filter { !$0.isEmpty } + (hasCode ? [L("has a one-time code")] : []) + (passkeys.isEmpty ? [] : [L("has a passkey")])).listed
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
        case .note: L("Secret Value")
        case .token: L("Token")
        case .sshKey: L("Private Key")
        }
    }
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
