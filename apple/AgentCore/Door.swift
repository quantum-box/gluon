import Foundation
import GluonCore

/// Lets in one program and nobody else, and turns its messages into requests to the agent. What the
/// listener accepts and what its clients may do come from the same `program`, so they cannot differ.
package final class Door: NSObject, NSXPCListenerDelegate {
    private let agent: Agent
    private let program: Program
    package init(_ agent: Agent, for program: Program) { (self.agent, self.program) = (agent, program) }

    /// Nil without a team: a listener that cannot tell who connects must not exist. Does not keep the door.
    /// Only tests give another `make`, so what they check is what is shipped.
    package func listener(team: String?, _ make: (String) -> NSXPCListener = { NSXPCListener(machServiceName: $0) }) -> NSXPCListener? {
        guard let team, let service = program.service(team: team) else { return nil }
        let l = make(service)
        l.setConnectionCodeSigningRequirement(program.requirement(team: team))
        l.delegate = self
        return l
    }

    package func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        let (client, agent) = (Client(agent, program, c), agent)
        c.exportedInterface = NSXPCInterface(with: AgentLink.self)
        if program == .app { c.remoteObjectInterface = NSXPCInterface(with: WindowLink.self) }
        c.exportedObject = client
        let id = client.id
        let gone: @Sendable () -> Void = { onMain { agent.left(id) } }
        (c.interruptionHandler, c.invalidationHandler) = (gone, gone)
        onMain { agent.joined(client) }
        c.activate()
        return true
    }
}

/// Keeps the order in which things arrived.
private func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(work) }
}

private final class Client: NSObject, AgentLink, Listening, @unchecked Sendable {
    let id = UUID()
    let program: Program
    private let agent: Agent
    private weak let connection: NSXPCConnection?

    init(_ agent: Agent, _ program: Program, _ c: NSXPCConnection) { (self.agent, self.program, connection) = (agent, program, c) }

    func send(_ op: UInt32, _ request: Data, _ file: FileHandle?, _ reply: @escaping @Sendable (Int32, Data) -> Void) {
        onMain { [agent, self] in
            Task {
                let (code, data) = await agent.answer(op, request, file, from: self)
                reply(code, data)
            }
        }
    }

    var caller: CallerChain { CallerChain(process: connection?.processIdentifier ?? 0) }

    @MainActor func ended(_ session: UInt64) {
        (connection?.remoteObjectProxy as? any WindowLink)?.ended(session)
    }
    @MainActor func opened() { (connection?.remoteObjectProxy as? any WindowLink)?.opened() }
    @MainActor func changed() { (connection?.remoteObjectProxy as? any WindowLink)?.changed() }
    @MainActor func showSettings() { (connection?.remoteObjectProxy as? any WindowLink)?.showSettings() }
    @MainActor func showQuick() { (connection?.remoteObjectProxy as? any WindowLink)?.showQuick() }
}
