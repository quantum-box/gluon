import Foundation

/// How a field is named for `vlt read`.
public struct Reference: Equatable, Sendable, Identifiable {
    /// As the row on the page.
    public let label: String
    public let text: String
    public var id: String { text + "\n" + label }
    public var command: String { "vlt read \(text.shellWord)" }
}

public extension String {
    /// One word for zsh, bash and fish, whatever is in it.
    var shellWord: String {
        let plain = !isEmpty && !hasPrefix("-") && utf8.allSatisfy { b in
            switch b { case 0x30...0x39, 0x41...0x5a, 0x61...0x7a, 0x2d...0x2f, 0x3a, 0x5f, 0x2b, 0x40, 0x2c: true; default: false }
        }
        guard !plain else { return self }
        // Inside quotes fish reads a backslash and the others do not, so neither it nor a quote stays there.
        var (out, inside) = ("", false)
        for c in unicodeScalars {
            let alone = c == "'" || c == "\\"
            if inside == alone { out += "'"; inside.toggle() }
            out += (alone ? "\\" : "") + String(c)
        }
        return isEmpty ? "''" : out + (inside ? "'" : "")
    }
}

public extension Item {
    /// Why nothing in this item can be named, or nil. The vault gives nothing then, whatever is asked.
    func whyNoReference(among items: [Item]) -> String? {
        if title.isEmpty { return "項目に名前がないので、指せません。" }
        if title.visible != title { return "項目の名前に見えない文字が入っているので、指せません。名前を打ち直してください。" }
        if title.contains("/") { return "項目の名前に「/」があるので、指せません。" }
        if items.contains(where: { $0.id != id && Data($0.title.utf8) == Data(title.utf8) }) { return "同じ名前の項目がほかにあるので、どちらも指せません。名前を変えると指せます。" }
        return nil
    }

    /// Only those that work. A name that two fields share means neither of them.
    func references(among items: [Item]) -> [Reference] {
        guard !damaged, whyNoReference(among: items) == nil else { return [] }
        let secret = switch kind { case .login: "password"; case .token: "credential"; case .sshKey: "private key"; case .note: "" }
        var all = [(String, String)]()
        if !username.isEmpty { all.append(("ユーザー名", "username")) }
        if hasSecret { all.append((kind.secretName, secret)) }
        if hasCode { all.append(("コード", "one-time password")) }
        all += fields.enumerated().map { (name(of: .field($0.offset)), $0.element.name) }
        if hasNotes { all.append(("メモ", "notesPlain")) }
        return all.filter { one in
            !one.1.isEmpty && !one.1.contains("/") && one.1.visible == one.1 && all.count { Data($0.1.utf8) == Data(one.1.utf8) } == 1
        }.map { Reference(label: $0.0, text: "op://Gluon/\(title)/\($0.1)") }
    }

    /// Other items with a passkey of the same account.
    func twins(among items: [Item]) -> [Item] {
        items.filter { other in other.id != id && other.passkeys.contains(where: passkeys.contains) }
    }
    /// How to tell them apart. When one was made is not stored, so nothing is claimed of it.
    func twinsNote(among items: [Item]) -> String? {
        let all = twins(among: items)
        guard !all.isEmpty else { return nil }
        let names = all.prefix(3).map { "「\($0.name.short(40))」" }.joined() + (all.count > 3 ? "ほか\(all.count - 3)件" : "")
        return "同じサイトの、同じユーザー名のパスキーが、\(names)にもあります。Gluonが付けた名前のままなら、最後の番号が大きい方が後のものです。消す前に、残す方でログインできるか確かめてください。"
    }
}

/// How the owner gets `vlt` into a terminal, and git to use the key. Only shown; nothing here is run.
public enum Setup {
    /// Nil if the app stands where the line could mean something else.
    public static func path(helpers: String) -> (zsh: String, fish: String)? {
        guard !helpers.isEmpty, helpers.hasPrefix("/"), helpers.utf8.allSatisfy({ b in
            switch b { case 0x30...0x39, 0x41...0x5a, 0x61...0x7a, 0x2d...0x2f, 0x5f, 0x20: true; default: false }
        }) else { return nil }
        return ("echo 'export PATH=\"$PATH:\(helpers)\"' >> ~/.zshrc", "fish_add_path --append \(helpers.shellWord)")
    }

    /// Asks ssh-keygen for the signature, but only through Gluon: the owner's other keys stay as they are.
    public static let gitProgram = #"printf '#!/bin/sh\nSSH_AUTH_SOCK="$HOME/.gluon-dev/agent.sock" exec /usr/bin/ssh-keygen "$@"\n' > ~/.gluon-dev/sign && chmod 700 ~/.gluon-dev/sign"#
    public static func git(publicKey: String) -> String {
        #"git config gpg.format ssh && git config gpg.ssh.program "$HOME/.gluon-dev/sign" && git config user.signingkey \#("key::\(publicKey)".shellWord) && git config commit.gpgsign true"#
    }
}
