import Foundation
import GluonCore
import Synchronization

// Only for tests: the shipped host's code in one program with a stand-in agent, over a real XPC connection.
//   serve <folder> <arguments from Chrome...>   as fake-host.mjs, but the folder's agent.json holds the agent's answers
//   checked <folder> <arguments...>             the same, but it must really have been started by Chrome
//   chrome <pid>                                whether that process counts as Chrome
//   setup <install|installed|remove> <app> <Chrome's folder>

struct Script: Decodable {
    var build = "test"
    var ready: UInt64 = 1
    var closed = false
    var failure: Int32 = 0
    var user = "dummy-user", password = "dummy-password-not-secret", code = "123456"
    /// Of a card or an address.
    var parts = [String: String]()

    enum Key: CodingKey { case build, ready, closed, failure, user, password, code, parts }
    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: Key.self)
        build = try c.decodeIfPresent(String.self, forKey: .build) ?? build
        ready = try c.decodeIfPresent(UInt64.self, forKey: .ready) ?? ready
        closed = try c.decodeIfPresent(Bool.self, forKey: .closed) ?? closed
        failure = try c.decodeIfPresent(Int32.self, forKey: .failure) ?? failure
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? user
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? password
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? code
        parts = try c.decodeIfPresent([String: String].self, forKey: .parts) ?? parts
    }
}

final class StandIn: NSObject, AgentLink, NSXPCListenerDelegate, Sendable {
    let folder: URL
    let script: Script
    init(_ folder: URL) throws {
        self.folder = folder
        script = try JSONDecoder().decode(Script.self, from: Data(contentsOf: folder.appending(path: "agent.json")))
    }
    func log(_ line: String) {
        let fd = open(folder.appending(path: "agent.log").path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        _ = (line + "\n").withCString { write(fd, $0, strlen($0)) }
        close(fd)
    }
    func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: AgentLink.self)
        c.exportedObject = self
        c.activate()
        return true
    }
    func send(_ op: UInt32, _ request: Data, _ file: FileHandle?, _ reply: @escaping @Sendable (Int32, Data) -> Void) {
        func answer(_ v: Value...) {
            var out = [UInt8]()
            Value.list(v).write(to: &out)
            reply(0, Data(out))
        }
        if op == AgentOp.hello.rawValue { return answer(.text(script.build)) }
        guard let v = try? request.withUnsafeBytes({ try Value(reading: $0) }) else { return reply(1, Data()) }
        log("\(op) \(v)")
        if op == FillOp.fill.rawValue {
            while FileManager.default.fileExists(atPath: folder.appending(path: "hold").path) { usleep(20_000) }
        }
        if script.failure != 0 { return reply(script.failure, Data()) }
        // The names are more than the real agent tells Chrome, to see that they go no further.
        if op == FillOp.find.rawValue {
            return answer(.number(script.ready), .list([.list([.bytes(Data(count: 16)), .text("leaked title"), .text("leaked user")])]))
        }
        if op == FillOp.save.rawValue { return answer() }
        guard case .list(let parts) = v, parts.count == (op == FillOp.search.rawValue ? 3 : 4) else { return reply(1, Data()) }
        if op == FillOp.search.rawValue, script.closed || parts[0] == .number(0) { return answer() }
        if [Wanted.card, .address].contains(where: { parts[0] == .number($0.rawValue) }) {
            var out = [UInt8]()
            Value.list(script.parts.map { .list([.text($0), .text($1)]) }).write(to: &out)
            return reply(0, Data(out))
        }
        if parts[0] == .number(Wanted.password.rawValue) { answer(.text(script.user), .text(script.password)) } else {
            answer(.text(script.code), .number(20))
        }
    }
}

let arguments = CommandLine.arguments
switch arguments[1] {
case "serve", "checked":
    let agent = try StandIn(URL(filePath: arguments[2]))
    let listener = NSXPCListener.anonymous()
    listener.delegate = agent
    listener.activate()
    let endpoint = listener.endpoint
    let client = FillClient(XPCTransport(build: "test") { NSXPCConnection(listenerEndpoint: endpoint) })
    ChromeHost.serve([arguments[0]] + arguments.dropFirst(3), startedByChrome: { arguments[1] == "serve" || ChromeHost.isChrome(getppid()) }, client)
    withExtendedLifetime((agent, listener)) {}
case "chrome":
    print(ChromeHost.isChrome(pid_t(arguments[2])!))
case "setup":
    let s = ChromeSetup(app: URL(filePath: arguments[3]), chrome: URL(filePath: arguments[4]))
    do {
        switch arguments[2] {
        case "install": try s.install()
        case "remove": try s.remove()
        default: break
        }
        print(s.isInstalled)
    } catch let t as ChromeSetup.Trouble { print(t) }
default: exit(2)
}
