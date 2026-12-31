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
        if title.isEmpty { return L("The item has no name, so it cannot be referred to.") }
        if title.visible != title { return L("The name of the item contains characters that cannot be seen, so it cannot be referred to. Please type the name again.") }
        if title.contains("/") { return L("The name of the item contains “/”, so it cannot be referred to.") }
        if items.contains(where: { $0.id != id && Data($0.title.utf8) == Data(title.utf8) }) { return L("Another item has the same name, so neither can be referred to. Change one of the names.") }
        return nil
    }

    /// Only those that work. A name that two fields share means neither of them.
    func references(among items: [Item]) -> [Reference] {
        guard !damaged, whyNoReference(among: items) == nil else { return [] }
        let secret = switch kind { case .login: "password"; case .token: "credential"; case .sshKey: "private key"; case .card: "number"; case .note, .address: "" }
        var all = [(String, String)]()
        if !username.isEmpty { all.append((kind.usernameName, "username")) }
        if hasSecret { all.append((kind.secretName, secret)) }
        if hasCode { all.append((L("Code"), "one-time password")) }
        all += fields.enumerated().map { (name(of: .field($0.offset)), $0.element.name) }
        if hasNotes { all.append((L("Notes"), "notesPlain")) }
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
        let names = sentences(all.prefix(3).map { L("“\($0.name.short(40))”") }) + (all.count > 3 ? L(" and \(all.count - 3) more") : "")
        return L("Passkeys for the same user name at the same site are also in \(names). If the items still have the names that Gluon gave them, the one with the highest number at the end is the newest. Before you delete one, check that you can sign in with the one you keep.")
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
    public static let gitProgram = #"printf '#!/bin/sh\nSSH_AUTH_SOCK="$HOME/\#(Edition.folder)/agent.sock" exec /usr/bin/ssh-keygen "$@"\n' > ~/\#(Edition.folder)/sign && chmod 700 ~/\#(Edition.folder)/sign"#
    public static func git(publicKey: String) -> String {
        #"git config gpg.format ssh && git config gpg.ssh.program "$HOME/\#(Edition.folder)/sign" && git config user.signingkey \#("key::\(publicKey)".shellWord) && git config commit.gpgsign true"#
    }
}
