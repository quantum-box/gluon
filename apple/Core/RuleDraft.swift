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
            if cleanName.isBlank { return L("Please enter a name") }
            if cleanName.unicodeScalars.count > 60 { return L("The name can have at most 60 characters") }
            if cleanName.visible != cleanName { return L("The name contains characters that cannot be seen. Please type it again") }
            if !forGit, taken.contains(cleanName) { return L("There is already a rule with this name. vlt chooses rules by their name, so please use another one") }
        case .host:
            let h = cleanHost
            if h.isEmpty { return L("Please enter the server") }
            if h.contains("/") || h.contains(":") { return L("Write only the name, like “api.example.com”, without https:// and without a path") }
            if !h.utf8.allSatisfy(Self.inHost) { return L("Only the letters a to z, digits, “-”, “_” and “.” can be used") }
            let labels = h.split(separator: ".", omittingEmptySubsequences: false)
            if h == "localhost" || h.hasSuffix(".localhost") || labels.last?.allSatisfy(\.isNumber) == true { return L("Nothing can be sent to localhost or to numbers like 127.0.0.1, because who is there can change") }
            if labels.count < 2 || labels.contains("") { return L("Write a name with a “.” in it, like “api.example.com”") }
            if h.utf8.count > 100 { return L("The server can have at most 100 characters") }
        case .path:
            let p = cleanPath
            if p.isEmpty { return L("Please enter a path") }
            if !p.hasPrefix("/") { return L("Please start with “/”") }
            if p.contains("?") || p.contains("#") { return L("“?” and “#” and what follows them cannot be written here. They can be added when the request is made") }
            let fixed = p.hasSuffix("/*") ? String(p.dropLast(2)) : p
            if fixed.contains("*") { return L("“*” can only be used in “/*” at the end. It means everything below that path") }
            if !p.utf8.allSatisfy({ (0x21...0x7e).contains($0) && !Array(#"\;"<>^`{|}"#.utf8).contains($0) }) { return "使えない文字があります。半角の英数字と記号で書いてください" }
            if p.contains("//") || p.split(separator: "/").contains(where: { $0.allSatisfy { $0 == "." } }) { return "「//」「.」「..」は使えません。サーバーによって読み方が変わるためです" }
            if p.utf8.count > 100 { return L("The path can have at most 100 characters") }
        case .methods:
            if methods.isEmpty { return L("Please choose at least one") }
        case .auth:
            if how == .basic, username.isEmpty || username.contains(":") { return L("Basic authentication needs a user name. This item has none, or it contains “:”") }
        case .header:
            let h = cleanHeader.lowercased()
            if h.isEmpty { return L("Please enter the name of the header") }
            if h.utf8.count > 40 || !h.utf8.allSatisfy({ Self.inHost($0) && $0 != 0x2e }) { return L("Only the letters a to z, digits, “-” and “_”, with at most 40 characters") }
            let known = ["host", "connection", "cookie", "te", "trailer", "transfer-encoding", "upgrade", "expect", "range", "via", "keep-alive", "user-agent", "idempotency-key"]
            if known.contains(h) || ["content-", "proxy-", "accept", "if-"].contains(where: h.hasPrefix) || h.hasSuffix("-version") {
                return L("This header has another purpose, so the secret cannot be put there")
            }
        case .port:
            if Self.number(port).map({ (1...65535).contains($0) }) != true { return L("A number from 1 to 65535. Usually it is 443") }
        case .body:
            if !(0...1024 * 1024).contains(body) { return L("At most 1 MB") }
        case .perHour:
            if Self.number(perHour).map({ (1...1000).contains($0) }) != true { return L("Please enter a number from 1 to 1000") }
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
    static var anybody: String { L("While the vault is open, a rule lets every program of yours on this Mac use what it allows, without asking. It cannot be limited to an AI.") }
    static var unlimited: String { L("What follows a “?” and the content are not limited.") }

    var http: Http? { if case .http(let h) = allows { h } else { nil } }
    var shortName: String { name.visible.short(60) }

    /// Whole days that are left, 0 once it has ended, nil if it has no end. A clock that was put back gives no
    /// more time, as in the vault.
    func daysLeft(_ now: Date = .now) -> Int? {
        guard let until else { return nil }
        let left = (until.timeIntervalSince(now) / 86400).rounded(.up)
        return left > Double(Self.days + 1) ? 0 : Int(max(0, left))
    }
    /// Soon or already without use.
    func isEnding(_ now: Date = .now) -> Bool { daysLeft(now).map { $0 <= 7 } ?? false }
    /// Nil for one that is not saved yet.
    var lasts: String? {
        switch daysLeft() {
        case nil: id.isEmpty ? nil : L("No end, because it was allowed before rules had one")
        case 0: L("Ended. It does not work until you renew it")
        case let left?: L("\(left) more days")
        }
    }

    /// All of it, a line for each thing.
    var facts: [(String, String)] { limits + (lasts.map { [(L("Lasts"), $0)] } ?? []) }
    private var limits: [(String, String)] {
        let times = (L("Limit"), L("up to \(perHour) times an hour"))
        guard let h = http else { return [(L("Allows"), L("Signatures for Git commits, tags and signed pushes. It cannot be limited to a repository")), times] }
        let body = h.methods.isSubset(of: [.get, .head]) ? [] : [(L("Content"), h.maxBody == 0 ? L("Not allowed") : L("up to \(h.maxBody.asSize)"))]
        return [(L("Allows"), L("Send \(h.methodNames)")), (L("Server"), h.path.hasSuffix("/*") ? L("\(h.address) (and everything below it)") : h.address), (L("Secret"), h.auth.name)] + body + [times]
    }

    /// For the shell. Nil if the name holds something nobody can see: whoever copies this must see all of it.
    var command: String? {
        guard let h = http, name.visible == name, let method = Http.Method.allCases.first(where: h.methods.contains) else { return nil }
        let path = h.path.hasSuffix("/*") ? h.path.dropLast() + L("REST") : h.path
        return "vlt http \(name.shellWord) \(method.rawValue) \(path.shellWord)"
    }
    var commandNeedsMore: Bool { http?.path.hasSuffix("/*") == true }
    /// `vlt` sends one only if it is told to.
    var commandMayHaveBody: Bool { http.map { $0.maxBody > 0 && !$0.methods.isSubset(of: [.get, .head]) } ?? false }
}

public extension Rule.Http {
    var address: String { "https://\(host.visible)\(port == 443 ? "" : ":\(port)")\(path.visible)" }
    var methodNames: String { Method.allCases.filter(methods.contains).map(\.rawValue).listed }
}
public extension Rule.Http.Auth {
    var name: String {
        switch self {
        case .bearer: L("Sent as a Bearer token")
        case .basic: L("Sent with the user name as Basic authentication")
        case .header(let name): L("Sent in the header “\(name.visible)”")
        }
    }
}
public extension Int {
    /// Exact, or the agent's question would seem to say something else.
    var asSize: String {
        if self > 0, self % (1024 * 1024) == 0 { return "\(self / 1024 / 1024)MB" }
        return self > 0 && self % 1024 == 0 ? "\(self / 1024)KB" : L("\(self) bytes")
    }
}

public extension Use {
    /// The caller first, then who started it.
    var caller: String { programs.first.map { $0.isBlank ? L("Unknown") : $0.visible.short(40) } ?? L("Unknown") }
    /// Whose secret it was, as far as that is known.
    var target: String? {
        guard let about else { return rule.map { L("Rule “\($0.visible.short(60))”") } }
        return rule.map { L("Rule “\($0.visible.short(60))” of \(about.visible)") } ?? about.visible
    }
    var parents: String { programs.dropFirst().map { $0.isBlank ? L("Unknown") : $0.visible.short(40) }.joined(separator: " ← ") }
}
