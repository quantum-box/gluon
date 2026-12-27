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
    private static let next = "パスワードはコピー済みです。次はコードです"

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
        case .interrupted: "鍵の入れ替えが途中で止まっています。今までの鍵のままで、保存はできません。"
        case .unconfirmed: "控えを更新できませんでした。読めますが、保存はできません。"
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
        await asking(refused: "取り消しました。何もコピーしていません") { [self] in
            copied = nil
            try await copy(part)
            if part == .secret, item.hasCode, selection == item.id { remember(item.id) }
            return clearsSoon("\(item.name(of: part))をコピーしました。60秒後にクリップボードから消します")
        }
    }

    public func copyCodeAsked() async {
        guard let item = selected, item.hasCode else { return }
        await asking(refused: "取り消しました。何もコピーしていません") { [self] in
            let left = try await copyCode()
            copied = nil
            if let left, left < 5 { return clearsSoon("まもなく切れます。使えなければ、もう一度コピーしてください") }
            return clearsSoon("コードをコピーしました。60秒後にクリップボードから消します")
        }
    }

    public func showAsked(_ part: SecretPart) async {
        await asking(refused: "取り消しました。何も表示していません") { [self] in
            try await reveal(part)
            return nil
        }
    }

    public func showCodeAsked() async {
        await asking(refused: "取り消しました。何も表示していません") { [self] in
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
        if let name { asking.say("\(name)をコピーしました") } else { asking.clearDone() }
    }

    /// Asks nothing: whoever wants a rule gone must not have to prove who they are first.
    public func stopAsked(_ rule: Rule, of item: Item) async {
        guard !stopping, !settling else { return }
        stopping = true
        let gone = await asking.quietly(about: "ルール「\(rule.shortName)」は、まだ使えるかもしれません。") { [self] in try await remove(rule, from: item) }
        stopping = false
        guard gone, selection == item.id else { return }
        asking.say("ルール「\(rule.shortName)」をやめました。もう使えません")
        settling = true
        try? await Task.sleep(for: readingTime)
        settling = false
    }

    public func deleteAsked(_ item: Item) async {
        await asking(refused: "取り消しました。何も変えていません") { [self] in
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
    var name: String { damaged ? "読めない項目" : title.isBlank ? "名前なし" : title.visible }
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
        case .notes: "メモ"
        case .field(let i): fields.indices.contains(i) && !fields[i].name.isBlank ? fields[i].name.visible : "ほかの欄"
        }
    }

    /// One sentence for a whole row.
    var spoken: String {
        if damaged { return "読めない項目、壊れています" }
        return ([name, username.visible, kind.name].filter { !$0.isEmpty } + (hasCode ? ["ワンタイムコードあり"] : []) + (passkeys.isEmpty ? [] : ["パスキーあり"])).joined(separator: "、")
    }

    /// Lists only what the item has.
    var lostByDeleting: String {
        if damaged { return "何の項目だったかは分かりません。元に戻せません。" }
        var all = [String]()
        if hasSecret { all.append(kind.secretName) }
        if hasCode { all.append("ワンタイムコード") }
        if !passkeys.isEmpty { all.append("パスキー\(passkeys.count)件") }
        if !rules.isEmpty { all.append("自動で使うルール\(rules.count)件") }
        if !fields.isEmpty { all.append("ほかの欄\(fields.count)件") }
        if hasNotes { all.append("メモ") }
        var text = (all.isEmpty ? "" : all.joined(separator: "、") + "が消えます。") + "元に戻せません。"
        if !passkeys.isEmpty {
            let most = 5
            text += "\n\n消えるパスキー:" + passkeys.prefix(most).map { "\n・\($0.spoken)" }.joined()
            if passkeys.count > most { text += "\n・ほか\(passkeys.count - most)件" }
        }
        if kind == .login { text += "\n\nサイトのアカウントは消えません。" }
        if !passkeys.isEmpty { text += "ただし、ほかに入る方法がなければ、アカウントに入れなくなります。先に、別の方法で入れるか確かめてください。" }
        return text
    }
    /// Beside the private half of an SSH key. Gluon uses one that it can only for git.
    var whoHoldsTheKey: String {
        publicKey == nil
            ? "これを持つ人は、サーバーに入れます。サーバーに登録するのは、これではなく公開鍵です。"
            : "これを持つ人は、あなたとして署名できます。公開鍵を登録したサーバーがあれば、そこにも入れます。人に渡すのは、これではなく公開鍵です。"
    }
    /// Before saving a change.
    var stopsByEditing: String? {
        rules.isEmpty ? nil : "続けて使うものは、保存した後で、もう一度許してください。止まるのは、\(rules.prefix(5).map { "「\($0.name.visible.short(30))」" }.joined())\(rules.count > 5 ? "ほか" : "")です。"
    }
}

public extension Item.Passkey {
    var spoken: String { "\(site.visible)（\(user.isBlank ? "ユーザー名なし" : user.visible.short(60))）" }
}

public extension Kind {
    var secretName: String {
        switch self {
        case .login: "パスワード"
        case .note: "秘密の値"
        case .token: "トークン"
        case .sshKey: "秘密鍵"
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
