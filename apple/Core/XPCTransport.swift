import Foundation
import Synchronization

/// The way to the agent. Every connection first says hello, so nothing secret leaves before the other
/// end has proved who it is and that it is the same build.
public final class XPCTransport: VaultTransport {
    /// Connections may be used from any thread.
    private struct Line: @unchecked Sendable {
        let c: NSXPCConnection
    }
    private let connection = Mutex<Line?>(nil)
    private let news = Mutex<(@Sendable (AgentNews) -> Void)?>(nil)
    private let build: String
    private let patience: Double
    private let make: @Sendable () throws -> NSXPCConnection

    /// `make` must set the requirement for the other end. `patience` is for an agent that is there but stuck.
    package init(build: String, patience: Double = 30, _ make: @escaping @Sendable () throws -> NSXPCConnection) {
        (self.build, self.patience, self.make) = (build, patience, make)
    }

    /// To the agent of this app. Without a team there is no way to recognise it, so there is no connection.
    public convenience init() { self.init(as: .app) }
    /// `program` must be what this one was signed as: the agent lets nobody else in at that service.
    package convenience init(as program: Program) {
        self.init(build: Identity.build) { try Self.connection(as: program, team: Identity.team) }
    }

    /// Only tests give another `make`, so what they check is what is shipped.
    package static func connection(
        as program: Program, team: String?, _ make: (String) -> NSXPCConnection = { NSXPCConnection(machServiceName: $0) }
    ) throws -> NSXPCConnection {
        guard let team else { throw Failure.unsigned }
        guard let service = program.service(team: team) else { throw Failure.notAllowed }
        let c = make(service)
        c.setCodeSigningRequirement(Program.agent.requirement(team: team))
        return c
    }

    public func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) { news.withLock { $0 = act } }

    /// Finds out whether the right agent answers.
    public func greet() throws { _ = try ready() }

    public func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
        let data = Data(wiping: request)
        // Every window starts with a look. Its other requests may take as long as they need.
        let limit: Double? = switch op {
        case AgentOp.look.rawValue, FillOp.find.rawValue, FillOp.findPasskeys.rawValue: patience
        case FillOp.fill.rawValue, FillOp.signIn.rawValue, FillOp.createPasskey.rawValue, FillOp.save.rawValue: patience * 4 // up to three questions of half a minute
        case FillOp.search.rawValue: patience * 10 // the owner looks through the items, and is asked then
        case CliOp.read.rawValue: patience * 4 // one question, which the phone may take longer to answer
        case CliOp.http.rawValue: patience * 4 // more than the agent waits for the server
        default: nil
        }
        return VaultReply(value: try ask(try ready(), op, data, file, limit: limit))
    }

    /// Whoever waits for an answer gets `unreachable`, and the agent takes its question back.
    package func close() { connection.withLock { $0 }?.c.invalidate() }

    private func ready() throws -> NSXPCConnection {
        if let line = connection.withLock({ $0 }) { return line.c }
        let c = try make()
        c.remoteObjectInterface = NSXPCInterface(with: AgentLink.self)
        c.exportedInterface = NSXPCInterface(with: WindowLink.self)
        c.exportedObject = Ears { [weak self] in self?.tell($0) }
        // Another program may answer next time, so an interrupted connection is not used again.
        c.interruptionHandler = { [weak self, weak c] in
            c?.invalidate()
            self?.lost(c)
        }
        c.invalidationHandler = { [weak self, weak c] in self?.lost(c) }
        c.activate()
        do {
            var hello = try Parts(try ask(c, AgentOp.hello.rawValue, Data([0x80]), nil, limit: 10), 1)
            guard try hello.text() == build else { throw Failure.outdated }
        } catch {
            c.invalidate()
            throw error is BadMessage ? Failure.outdated : error
        }
        let line = Line(c: c)
        let used = connection.withLock { current in
            if current == nil { current = line }
            return current ?? line
        }
        if used.c !== c { c.invalidate() } // another call was faster
        return used.c
    }

    private func lost(_ c: NSXPCConnection?) {
        guard let c else { return }
        let id = ObjectIdentifier(c)
        let was = connection.withLock { current in
            guard let now = current, ObjectIdentifier(now.c) == id else { return false }
            current = nil
            return true
        }
        if was { tell(.lost) }
    }

    private func tell(_ n: AgentNews) { news.withLock { $0 }?(n) }

    private func ask(_ c: NSXPCConnection, _ op: UInt32, _ request: Data, _ file: FileHandle?, limit: Double? = nil) throws -> Value {
        let answer = Answer()
        let link = c.remoteObjectProxyWithErrorHandler { [weak self, weak c] e in
            c?.invalidate() // also if it broke before it was kept
            self?.lost(c)
            answer.give(.failure((e as NSError).code == NSXPCConnectionCodeSigningRequirementFailure ? .impostor : .unreachable))
        }
        guard let link = link as? any AgentLink else { throw Failure.unreachable }
        link.send(op, request, file) { code, reply in
            answer.give(code == 0 ? .success(reply) : .failure(Failure(rawValue: code) ?? .badRequest))
        }
        return try answer.wait(limit).withUnsafeBytes { try Value(reading: $0) }
    }

    deinit { close() }
}

/// All that a program filling in pages can do. Calls block, for as long as the owner is asked, and must
/// not run on the main thread.
package struct FillClient: Sendable {
    /// As the browser named the page. It is read by the vault alone.
    package enum Page: Sendable {
        case address(String)
        /// Says nothing of `https`, so the owner is told that it is not known.
        case host(String)
        /// Of a suggestion that macOS showed. Needs its item.
        case suggested(String)
        /// A frame in a page of another site. The owner is told both.
        case embedded(String, in: String)

        var values: [Value] {
            switch self {
            case .address(let s): [.number(1), .text(s)]
            case .host(let s): [.number(2), .text(s)]
            case .suggested(let s): [.number(3), .text(s)]
            case .embedded(let s, let outer): [.number(4), .list([.text(s), .text(outer)])]
            }
        }
    }
    /// For the owner to choose from, already without characters that could mislead.
    package struct Choice: Hashable, Sendable {
        package let item: Data
        package let title: String
        package let username: String
        /// The credential id, if this is a passkey.
        package var passkey: Data?
    }

    /// What a site wants signed. The hash covers the page's origin, which only the browser knows.
    package struct Login: Equatable, Sendable {
        package let site: String
        package let hash: Data
        /// None: any passkey of the site.
        package let allowed: [Data]
        package init(site: String, hash: Data, allowed: [Data]) { (self.site, self.hash, self.allowed) = (site, hash, allowed) }
    }
    package struct Signed: Equatable, Sendable {
        package let userHandle: Data
        package let credential: Data
        package let authenticatorData: Data
        package let signature: Data
    }
    /// The hash is not needed: an attestation of the kind `none` signs nothing.
    package struct NewPasskey: Equatable, Sendable {
        package let site: String
        package let userName: String
        package let userHandle: Data
        package let excluded: [Data]
        /// COSE numbers.
        package let algorithms: [Int]
        package init(site: String, userName: String, userHandle: Data, excluded: [Data], algorithms: [Int]) {
            (self.site, self.userName, self.userHandle, self.excluded, self.algorithms) = (site, userName, userHandle, excluded, algorithms)
        }
    }

    private let transport: XPCTransport

    package init(_ transport: XPCTransport) { self.transport = transport }
    package init(as program: Program) { self.init(XPCTransport(as: program)) }

    package func find(_ wanted: Wanted, _ page: Page) throws -> (ready: Ready, choices: [Choice]) {
        var p = try ask(.find, [.number(wanted.rawValue)] + page.values)
        return (try Self.ready(&p), try p.each(parts: 3) { Choice(item: try $0.bytes(), title: try $0.text(), username: try $0.text()) })
    }
    package func password(_ page: Page, item: Data? = nil) throws -> (username: String, password: String) {
        var p = try fill(.password, page, item)
        return (try p.text(), try p.text())
    }
    package func code(_ page: Page, item: Data? = nil) throws -> (code: String, secondsLeft: Int) {
        var p = try fill(.code, page, item)
        return (try p.text(), try p.count())
    }
    /// Everything in a card or an address that a page may ask for, by the names of HTML's autocomplete.
    package func parts(_ wanted: Wanted, _ page: Page) throws -> [String: String] {
        guard wanted.isOfNoSite else { throw Failure.badRequest }
        var p = try ask(.fill, [.number(wanted.rawValue)] + page.values + [.maybe(nil)], nil)
        return try Self.parts(&p)
    }
    private static func parts(_ p: inout Parts) throws -> [String: String] {
        var all = [String: String]()
        while !p.isEmpty {
            var one = try Parts(try p.next(), 2)
            all[try one.text()] = try one.text()
        }
        return all
    }
    package enum Found: Equatable, Sendable { case nothing, login(username: String, password: String), code(String), parts([String: String]) }
    /// Opens Gluon's own search. Without `wanted` there is nothing to fill in, and the page is not looked at.
    package func search(_ wanted: Wanted?, _ page: Page) throws -> Found {
        var p = try ask(.search, [.number(wanted?.rawValue ?? 0)] + page.values, nil)
        guard !p.isEmpty else { return .nothing }
        switch wanted {
        case .password: return .login(username: try p.text(), password: try p.text())
        case .code: return .code(try p.text())
        case .card, .address: return .parts(try Self.parts(&p))
        case nil: throw BadMessage()
        }
    }
    /// What the owner typed there, for the owner to agree to.
    package func save(_ page: Page, username: String, password: String) throws {
        _ = try ask(.save, page.values + [.text(username), .text(password)], 0)
    }
    /// One that was made there, in case it is never saved.
    package func keepMade(_ page: Page, password: String) throws { _ = try ask(.made, page.values + [.text(""), .text(password)], 0) }

    package func passkeys(for l: Login) throws -> (ready: Ready, choices: [Choice]) {
        var p = try ask(.findPasskeys, [.text(l.site), Self.list(l.allowed)])
        return (try Self.ready(&p), try p.each(parts: 4) {
            let (item, passkey) = (try $0.bytes(), try $0.bytes())
            return Choice(item: item, title: try $0.text(), username: try $0.text(), passkey: passkey)
        })
    }
    package func signIn(_ l: Login, with choice: Choice? = nil) throws -> Signed {
        try signIn(l, choice.flatMap { c in c.passkey.map { .list([.bytes(c.item), .bytes($0)]) } })
    }
    package func signIn(_ l: Login, item: Data, passkey: Data) throws -> Signed { try signIn(l, .list([.bytes(item), .bytes(passkey)])) }
    private func signIn(_ l: Login, _ chosen: Value?) throws -> Signed {
        var p = try ask(.signIn, [.text(l.site), .bytes(l.hash), Self.list(l.allowed), .maybe(chosen)], 4)
        return Signed(userHandle: try p.bytes(), credential: try p.bytes(), authenticatorData: try p.bytes(), signature: try p.bytes())
    }
    package func create(_ n: NewPasskey) throws -> (credential: Data, attestation: Data) {
        // Our messages have no negative numbers, and every signature algorithm has one.
        let algorithms = n.algorithms.filter { $0 < 0 }.map { Value.number(UInt64($0.magnitude)) }
        var p = try ask(.createPasskey, [.text(n.site), .text(n.userName), .bytes(n.userHandle), Self.list(n.excluded), .list(algorithms)])
        return (try p.bytes(), try p.bytes())
    }
    private static func list(_ all: [Data]) -> Value { .list(all.map(Value.bytes)) }
    private static func ready(_ p: inout Parts) throws -> Ready {
        guard let ready = Ready(rawValue: try p.number()) else { throw BadMessage() }
        return ready
    }

    /// From any thread. Ends a call that is waiting, and the question on the screen.
    package func cancel() { transport.close() }

    private func fill(_ wanted: Wanted, _ page: Page, _ item: Data?) throws -> Parts {
        try ask(.fill, [.number(wanted.rawValue)] + page.values + [.maybe(item.map(Value.bytes))])
    }
    private func ask(_ op: FillOp, _ values: [Value], _ parts: Int? = 2) throws -> Parts {
        var bytes = [UInt8]()
        Value.list(values).write(to: &bytes)
        return try Parts(try transport.send(op.rawValue, bytes, nil).value, parts)
    }
}

/// All that `vlt` can do. Calls block.
package struct CLIClient: Sendable {
    package struct Header: Equatable, Sendable {
        package let name: String
        package let value: String
        package init(name: String, value: String) { (self.name, self.value) = (name, value) }
    }
    package struct Request: Equatable, Sendable {
        package let rule: String
        package let method: String
        /// The path and what follows it.
        package let target: String
        package let headers: [Header]
        package let body: Data
        package init(rule: String, method: String, target: String, headers: [Header] = [], body: Data = Data()) {
            (self.rule, self.method, self.target, self.headers, self.body) = (rule, method, target, headers, body)
        }
    }
    package struct Response: Equatable, Sendable {
        package let status: Int
        package let headers: [Header]
        package let body: Data
    }

    private let transport: XPCTransport
    package init(_ transport: XPCTransport) { self.transport = transport }

    package func read(_ reference: String) throws -> String {
        var p = try ask(.read, [.text(reference)], 1)
        return try p.text()
    }
    package func http(_ r: Request) throws -> Response {
        let headers = r.headers.map { Value.list([.text($0.name), .text($0.value)]) }
        var p = try ask(.http, [.text(r.rule), .text(r.method), .text(r.target), .list(headers), .bytes(r.body)], 3)
        return Response(status: try p.count(), headers: try p.each(parts: 2) { Header(name: try $0.text(), value: try $0.text()) }, body: try p.bytes())
    }

    private func ask(_ op: CliOp, _ values: [Value], _ parts: Int) throws -> Parts {
        var bytes = [UInt8]()
        Value.list(values).write(to: &bytes)
        return try Parts(try transport.send(op.rawValue, bytes, nil).value, parts)
    }
}

private final class Ears: NSObject, WindowLink {
    private let act: @Sendable (AgentNews) -> Void
    init(_ act: @escaping @Sendable (AgentNews) -> Void) { self.act = act }
    func ended(_ session: UInt64) { act(.ended(session)) }
    func opened() { act(.opened) }
    func changed() { act(.changed) }
    func showSettings() { act(.settings) }
    func showQuick() { act(.quick) }
}

private final class Answer: Sendable {
    private let result = Mutex<Result<Data, Failure>?>(nil)
    private let done = DispatchSemaphore(value: 0)

    func give(_ r: Result<Data, Failure>) {
        result.withLock { if $0 == nil { $0 = r } }
        done.signal()
    }
    func wait(_ limit: Double?) throws -> Data {
        _ = done.wait(timeout: limit.map { .now() + $0 } ?? .distantFuture)
        guard let r = result.withLock({ $0 }) else { throw Failure.unreachable }
        return try r.get()
    }
}
