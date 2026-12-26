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
    private let ended = Mutex<(@Sendable (UInt64?) -> Void)?>(nil)
    private let build: String
    private let patience: Double
    private let make: @Sendable () throws -> NSXPCConnection

    /// `make` must set the requirement for the other end. `patience` is for an agent that is there but stuck.
    package init(build: String, patience: Double = 30, _ make: @escaping @Sendable () throws -> NSXPCConnection) {
        (self.build, self.patience, self.make) = (build, patience, make)
    }

    /// To the agent of this app. Without a team there is no way to recognise it, so there is no connection.
    public convenience init() {
        self.init(build: Identity.build) { try Self.connection(team: Identity.team) }
    }

    /// Only tests give another `make`, so what they check is what is shipped.
    package static func connection(
        team: String?, _ make: (String) -> NSXPCConnection = { NSXPCConnection(machServiceName: $0) }
    ) throws -> NSXPCConnection {
        guard let team else { throw Failure.unsigned }
        let c = make(Identity.service(team: team))
        c.setCodeSigningRequirement(Program.agent.requirement(team: team))
        return c
    }

    public func onEnd(_ act: @escaping @Sendable (UInt64?) -> Void) { ended.withLock { $0 = act } }

    /// Finds out whether the right agent answers.
    public func greet() throws { _ = try ready() }

    public func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
        let data = Data(wiping: request)
        // Every window starts with a look. Other requests may take as long as they need.
        return VaultReply(value: try ask(try ready(), op, data, file, limit: op == AgentOp.look.rawValue ? patience : nil))
    }

    private func ready() throws -> NSXPCConnection {
        if let line = connection.withLock({ $0 }) { return line.c }
        let c = try make()
        c.remoteObjectInterface = NSXPCInterface(with: AdminLink.self)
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
        if was { tell(nil) }
    }

    private func tell(_ session: UInt64?) { ended.withLock { $0 }?(session) }

    private func ask(_ c: NSXPCConnection, _ op: UInt32, _ request: Data, _ file: FileHandle?, limit: Double? = nil) throws -> Value {
        let answer = Answer()
        let link = c.remoteObjectProxyWithErrorHandler { [weak self, weak c] e in
            c?.invalidate() // also if it broke before it was kept
            self?.lost(c)
            answer.give(.failure((e as NSError).code == NSXPCConnectionCodeSigningRequirementFailure ? .impostor : .unreachable))
        }
        guard let link = link as? any AdminLink else { throw Failure.unreachable }
        link.send(op, request, file) { code, reply in
            answer.give(code == 0 ? .success(reply) : .failure(Failure(rawValue: code) ?? .badRequest))
        }
        return try answer.wait(limit).withUnsafeBytes { try Value(reading: $0) }
    }

    deinit { connection.withLock { $0 }?.c.invalidate() }
}

private final class Ears: NSObject, WindowLink {
    private let act: @Sendable (UInt64) -> Void
    init(_ act: @escaping @Sendable (UInt64) -> Void) { self.act = act }
    func ended(_ session: UInt64) { act(session) }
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
