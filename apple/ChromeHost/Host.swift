import Foundation
import GluonCore
import Security

/// One question from our Chrome extension, passed on to the agent.
enum ChromeHost {
    /// What Chrome gives as the first argument.
    static let caller = Edition.chromeExtension
    /// Of what we and the extension say to each other, as in its policy.js. Either of us can be the newer one: the
    /// extension comes and is loaded at other times than the app. Raised whenever the other side could take a
    /// message for something else than it means, or would miss something.
    static let talk = 2
    static let messageMax = 4096

    /// Answers once. A caller who should not be here learns nothing but `refused`.
    static func serve(_ arguments: [String], startedByChrome: () -> Bool, _ client: FillClient, from input: Int32 = STDIN_FILENO, to output: Int32 = STDOUT_FILENO) {
        guard arguments.count == 2, arguments[1] == caller, startedByChrome(), let asked = Request.read(from: input) else {
            return write(["error": "refused"], to: output)
        }
        let request: Request
        switch asked {
        case .request(let r): request = r
        case .byAnOlderOne: return write(["state": "reload", "error": "reload"], to: output)
        case .byANewerOne: return write(["state": "update", "error": "update"], to: output)
        }
        // Chrome closes the pipe when the page has gone. It sends nothing else, so any more ends this too.
        Thread.detachNewThread {
            _ = read(input, 1)
            client.cancel() // the agent takes its question back
            _exit(0)
        }
        write(answer(request, client), to: output)
    }

    struct Request: Equatable {
        enum Op: String { case available, fill, save }
        struct Typed: Equatable { let user: String, password: String }
        let op: Op
        let wanted: Wanted
        /// Only to save it.
        let typed: Typed?
        /// Only passed on: the vault alone reads it.
        let origin: String

        enum Asked: Equatable {
            case request(Request)
            /// Whatever it wants, it may mean something else by it. The older one of the two must become newer.
            case byAnOlderOne, byANewerOne
        }

        static func read(from input: Int32) -> Asked? {
            guard let head = ChromeHost.read(input, 4) else { return nil }
            let size = head.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
            guard 1...messageMax ~= size, let body = ChromeHost.read(input, size),
                  let m = try? JSONDecoder().decode([String: String].self, from: body) else { return nil }
            // Until 0.4.0 the extension sent its own version instead.
            if m["version"] != nil { return .byAnOlderOne }
            guard let theirs = m["talk"].flatMap(Int.init) else { return nil }
            if theirs != talk { return theirs < talk ? .byAnOlderOne : .byANewerOne }
            return Request(m).map(Asked.request)
        }
        private init?(_ m: [String: String]) {
            guard let op = m["op"].flatMap(Op.init), let origin = m["origin"] else { return nil }
            if op == .save {
                guard m.count == 5, let user = m["user"], let password = m["password"] else { return nil }
                (self.op, self.origin, wanted, typed) = (op, origin, .password, Typed(user: user, password: password))
                return
            }
            guard m.count == 4 else { return nil }
            typed = nil
            switch m["kind"] {
            case "password": wanted = .password
            case "otp": wanted = .code
            default: return nil
            }
            (self.op, self.origin) = (op, origin)
        }
    }

    static func answer(_ r: Request, _ client: FillClient) -> [String: String] {
        let page = FillClient.Page.address(r.origin)
        do {
            switch (r.op, r.wanted) {
            case (.available, _):
                switch try client.find(r.wanted, page).ready {
                case .nothing: return ["state": "no"]
                case .yes: return ["state": "yes"]
                case .locked: return ["state": "locked"]
                case .openGluon: return ["state": "openGluon"]
                }
            case (.fill, .password):
                let r = try client.password(page)
                return ["user": r.username, "password": r.password]
            case (.fill, .code): return ["code": try client.code(page).code]
            case (.save, _):
                guard let t = r.typed else { throw Failure.badRequest }
                try client.save(page, username: t.user, password: t.password)
                return ["saved": "yes"]
            }
        } catch {
            // Only what helps the owner. Everything else looks the same.
            return switch error as? Failure {
            case .openGluon: ["error": "openGluon"]
            case .notFound: ["error": "notFound"]
            default: ["error": "refused"]
            }
        }
    }

    /// Makes misuse by another program harder, but proves nothing: one that starts the real Chrome gets past it.
    static func isChrome(_ pid: pid_t) -> Bool {
        var code: SecCode?, rule: SecRequirement?
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess
            && SecRequirementCreateWithString(chrome as CFString, [], &rule) == errSecSuccess
            && code.flatMap { c in rule.map { SecCodeCheckValidity(c, [], $0) } } == errSecSuccess
    }
    /// Google's own rule for Chrome with its Developer ID, without the test versions. The team is Google's.
    static let chrome = """
        identifier "com.google.Chrome" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = EQHXZ8M8AV
        """

    /// Exactly so many bytes, or nil if the input ends before.
    private static func read(_ input: Int32, _ count: Int) -> Data? {
        var data = Data(count: count), at = 0
        while at < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress! + at, count - at) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            at += n
        }
        return data
    }

    private static func write(_ reply: [String: String], to output: Int32) {
        guard let body = try? JSONEncoder().encode(reply) else { return }
        let message = withUnsafeBytes(of: UInt32(body.count)) { Data($0) } + body
        var at = 0
        while at < message.count {
            let n = message.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + at, message.count - at) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return } // Chrome has gone
            at += n
        }
    }
}
