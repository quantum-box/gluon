import Foundation

/// What the form of a rule holds. Finds slips before the owner is asked, and tells each beside its field. The
/// vault judges again, so this refuses only what the vault surely would.
public struct RuleDraft: Equatable, Sendable {
    public enum Field: Hashable, CaseIterable, Sendable { case name, host, path, methods, auth, header, port, body, perHour }
    public enum How: Hashable, CaseIterable, Sendable { case bearer, basic, header }

    public let forGit: Bool
    /// The one that is changed, or nil for a new one.
    public let before: Rule?
    public var name = ""
    public var host = ""
    public var path = ""
    public var methods: Set<Rule.Http.Method> = [.get]
    public var how = How.bearer
    public var header = ""
    public var port = "443"
    /// In bytes.
    public var body = 64 * 1024
    public var perHour = "\(Rule.usualPerHour)"

    private let username: String
    private let taken: Set<String>

    public init(for item: Item, among items: [Item], changing rule: Rule? = nil) {
        (before, username) = (rule, item.username)
        // `vlt` knows a rule by its name alone.
        taken = Set(items.flatMap(\.rules).filter { $0.http != nil && $0.id != rule?.id }.map(\.name))
        forGit = rule.map { $0.http == nil } ?? (item.kind == .sshKey)
        if let rule {
            (name, perHour) = (rule.name, "\(rule.perHour)")
            guard let h = rule.http else { return }
            (host, path, methods, port, body) = (h.host, h.path, h.methods, "\(h.port)", h.maxBody)
            switch h.auth {
            case .bearer: how = .bearer
            case .basic: how = .basic
            case .header(let name): (how, header) = (.header, name)
            }
        } else if forGit { name = "Git" } else {
            if item.kind == .login, !item.username.isEmpty { how = .basic }
            // Only a proposal, and only one that fits.
            if let link = item.sites.first?.link, let known = link.host(), link.port == nil {
                host = known
                if problem(.host) != nil { host = "" }
            }
        }
    }

    /// For the filled button, which is off while something needed is empty.
    public var isComplete: Bool { !fields.contains(where: isEmpty) }
    public var fields: [Field] { forGit ? [.name, .perHour] : Field.allCases.filter { $0 != .header || how == .header } }
    public var problems: [Field] { fields.filter { problem($0) != nil } }

    public func isEmpty(_ f: Field) -> Bool {
        switch f {
        case .name: name.isBlank
        case .host: host.isBlank
        case .path: path.isBlank
        case .header: header.isBlank
        case .port: port.isBlank
        case .perHour: perHour.isBlank
        case .methods: methods.isEmpty
        case .auth, .body: false
        }
    }

    /// Nil if the field is fine.
    public func problem(_ f: Field) -> String? {
        switch f {
        case .name:
            if cleanName.isBlank { return "名前を入れてください" }
            if cleanName.unicodeScalars.count > 60 { return "名前は60文字までです" }
            if cleanName.visible != cleanName { return "名前に、見えない文字が入っています。打ち直してください" }
            if !forGit, taken.contains(cleanName) { return "同じ名前のルールがもうあります。vltはルールを名前で選ぶので、別の名前にしてください" }
        case .host:
            let h = cleanHost
            if h.isEmpty { return "送り先を入れてください" }
            if h.contains("/") || h.contains(":") { return "「api.example.com」のように、名前だけを書いてください。https:// とパスは要りません" }
            if !h.utf8.allSatisfy(Self.inHost) { return "使えるのは、半角の英字、数字、「-」「_」「.」だけです" }
            let labels = h.split(separator: ".", omittingEmptySubsequences: false)
            if h == "localhost" || h.hasSuffix(".localhost") || labels.last?.allSatisfy(\.isNumber) == true { return "localhostと、127.0.0.1のような番号には送れません。そこにいる相手が変わるためです" }
            if labels.count < 2 || labels.contains("") { return "「api.example.com」のように、「.」のある名前を書いてください" }
            if h.utf8.count > 100 { return "送り先は100文字までです" }
        case .path:
            let p = cleanPath
            if p.isEmpty { return "パスを入れてください" }
            if !p.hasPrefix("/") { return "「/」で始めてください" }
            if p.contains("?") || p.contains("#") { return "「?」と「#」から後ろは書けません。頼むときに付けられます" }
            let fixed = p.hasSuffix("/*") ? String(p.dropLast(2)) : p
            if fixed.contains("*") { return "「*」は、最後の「/*」だけに使えます。その下の全部、という意味です" }
            if !p.utf8.allSatisfy({ (0x21...0x7e).contains($0) && !Array(#"\;"<>^`{|}"#.utf8).contains($0) }) { return "使えない文字があります。半角の英数字と記号で書いてください" }
            if p.contains("//") || p.split(separator: "/").contains(where: { $0.allSatisfy { $0 == "." } }) { return "「//」「.」「..」は使えません。サーバーによって読み方が変わるためです" }
            if p.utf8.count > 100 { return "パスは100文字までです" }
        case .methods:
            if methods.isEmpty { return "1つ以上選んでください" }
        case .auth:
            if how == .basic, username.isEmpty || username.contains(":") { return "Basicには、ユーザー名が要ります。この項目にはないか、「:」が入っています" }
        case .header:
            let h = cleanHeader.lowercased()
            if h.isEmpty { return "ヘッダーの名前を入れてください" }
            if h.utf8.count > 40 || !h.utf8.allSatisfy({ Self.inHost($0) && $0 != 0x2e }) { return "半角の英字、数字、「-」「_」で、40文字までです" }
            let known = ["host", "connection", "cookie", "te", "trailer", "transfer-encoding", "upgrade", "expect", "range", "via", "keep-alive", "user-agent", "idempotency-key"]
            if known.contains(h) || ["content-", "proxy-", "accept", "if-"].contains(where: h.hasPrefix) || h.hasSuffix("-version") {
                return "このヘッダーには別の役目があるので、秘密は入れられません"
            }
        case .port:
            if Self.number(port).map({ (1...65535).contains($0) }) != true { return "1から65535までの数です。普通は443です" }
        case .body:
            if !(0...1024 * 1024).contains(body) { return "1MBまでです" }
        case .perHour:
            if Self.number(perHour).map({ (1...1000).contains($0) }) != true { return "1から1000までの数を入れてください" }
        }
        return nil
    }

    /// Nil while there is a problem.
    public var rule: Rule? {
        guard problems.isEmpty, let times = Self.number(perHour) else { return nil }
        let allows: Rule.Allows
        if forGit { allows = .signGit } else {
            guard let port = Self.number(port) else { return nil }
            let auth: Rule.Http.Auth = switch how {
            case .bearer: .bearer
            case .basic: .basic
            case .header: .header(cleanHeader)
            }
            allows = .http(.init(host: cleanHost, port: port, methods: methods, path: cleanPath, auth: auth, maxBody: body))
        }
        guard var changed = before else { return Rule(name: cleanName, perHour: times, allows: allows) }
        (changed.name, changed.perHour, changed.allows) = (cleanName, times, allows)
        return changed
    }

    /// Shows what will be saved, when the owner leaves a field: a Japanese keyboard types wide letters.
    public mutating func tidy(_ f: Field) {
        guard problem(f) == nil else { return }
        switch f {
        case .host: host = cleanHost
        case .path: path = cleanPath
        case .header: header = cleanHeader
        case .port: port = Self.clean(port)
        case .perHour: perHour = Self.clean(perHour)
        case .name, .methods, .auth, .body: break
        }
    }

    /// Beside which field a refusal of the agent belongs. Nil: beside none of them.
    public static func field(of failure: Failure) -> Field? {
        switch failure {
        case .badCredential: .auth
        case .alreadyExists: .name
        default: nil
        }
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanHost: String { Self.clean(host).lowercased() }
    private var cleanPath: String { Self.clean(path) }
    private var cleanHeader: String { Self.clean(header) }

    private static func inHost(_ b: UInt8) -> Bool {
        switch b { case 0x30...0x39, 0x61...0x7a, 0x2d, 0x2e, 0x5f: true; default: false }
    }
    /// Also as a Japanese keyboard types it.
    private static func clean(_ s: String) -> String { (s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s).trimmingCharacters(in: .whitespacesAndNewlines) }
    private static func number(_ s: String) -> Int? {
        let t = clean(s)
        return t.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int(t) : nil
    }
}

// MARK: What is said of a rule

public extension Rule {
    static let most = 16
    /// True of every rule.
    static let anybody = "ルールがあると、保管庫が開いている間は、このMacで動くあなたのどのプログラムも、確認なしでこの範囲を使えます。AIだけに絞ることはできません。"
    static let unlimited = "「?」の後ろと本文の中身は、制限しません。"

    var http: Http? { if case .http(let h) = allows { h } else { nil } }
    var shortName: String { name.visible.short(60) }

    /// All of it, a line for each thing.
    var facts: [(String, String)] {
        let times = ("回数", "1時間に\(perHour)回まで")
        guard let h = http else { return [("できること", "Gitのコミット、タグ、署名付きpushへの署名。リポジトリは選べません"), times] }
        let body = h.methods.isSubset(of: [.get, .head]) ? [] : [("本文", h.maxBody == 0 ? "付けられません" : "\(h.maxBody.asSize)まで")]
        return [("できること", "\(h.methodNames)を送る"), ("送り先", h.address + (h.path.hasSuffix("/*") ? "（この下の全部）" : "")), ("秘密", h.auth.name)] + body + [times]
    }

    /// For the shell. Nil if the name holds something nobody can see: whoever copies this must see all of it.
    var command: String? {
        guard let h = http, name.visible == name, let method = Http.Method.allCases.first(where: h.methods.contains) else { return nil }
        let path = h.path.hasSuffix("/*") ? h.path.dropLast() + "続き" : h.path
        return "vlt http \(name.shellWord) \(method.rawValue) \(path.shellWord)"
    }
    var commandNeedsMore: Bool { http?.path.hasSuffix("/*") == true }
    /// `vlt` sends one only if it is told to.
    var commandMayHaveBody: Bool { http.map { $0.maxBody > 0 && !$0.methods.isSubset(of: [.get, .head]) } ?? false }
}

public extension Rule.Http {
    var address: String { "https://\(host.visible)\(port == 443 ? "" : ":\(port)")\(path.visible)" }
    var methodNames: String { Method.allCases.filter(methods.contains).map(\.rawValue).joined(separator: "、") }
}
public extension Rule.Http.Auth {
    var name: String {
        switch self {
        case .bearer: "Bearerトークンとして送る"
        case .basic: "ユーザー名と一緒に、Basic認証で送る"
        case .header(let name): "ヘッダー「\(name.visible)」に入れて送る"
        }
    }
}
public extension Int {
    /// Exact, or the agent's question would seem to say something else.
    var asSize: String {
        if self > 0, self % (1024 * 1024) == 0 { return "\(self / 1024 / 1024)MB" }
        return self > 0 && self % 1024 == 0 ? "\(self / 1024)KB" : "\(self)バイト"
    }
}

public extension Use {
    /// The caller first, then who started it.
    var caller: String { programs.first.map { $0.isBlank ? "不明" : $0.visible.short(40) } ?? "不明" }
    /// Whose secret it was, as far as that is known.
    var target: String? {
        guard let about else { return rule.map { "ルール「\($0.visible.short(60))」" } }
        return about.visible + (rule.map { "のルール「\($0.visible.short(60))」" } ?? "")
    }
    var parents: String { programs.dropFirst().map { $0.isBlank ? "不明" : $0.visible.short(40) }.joined(separator: " ← ") }
}
