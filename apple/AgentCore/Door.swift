import Foundation
import GluonCore

/// Lets in the app and nobody else, and turns its messages into requests to the agent.
package final class Door: NSObject, NSXPCListenerDelegate {
    private let agent: Agent
    package init(_ agent: Agent) { self.agent = agent }

    /// Nil without a team: a listener that cannot tell who connects must not exist.
    /// Only tests give another `make`, so what they check is what is shipped.
    package static func listener(team: String?, _ make: (String) -> NSXPCListener = { NSXPCListener(machServiceName: $0) }) -> NSXPCListener? {
        guard let team else { return nil }
        let l = make(Identity.service(team: team))
        l.setConnectionCodeSigningRequirement(Program.app.requirement(team: team))
        return l
    }

    package func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        let (client, agent) = (Client(agent, c), agent)
        c.exportedInterface = NSXPCInterface(with: AdminLink.self)
        c.remoteObjectInterface = NSXPCInterface(with: WindowLink.self)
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

private final class Client: NSObject, AdminLink, Listening, @unchecked Sendable {
    let id = UUID()
    private let agent: Agent
    private weak let connection: NSXPCConnection?

    init(_ agent: Agent, _ c: NSXPCConnection) { (self.agent, connection) = (agent, c) }

    func send(_ op: UInt32, _ request: Data, _ file: FileHandle?, _ reply: @escaping @Sendable (Int32, Data) -> Void) {
        onMain { [agent, id] in
            Task {
                let (code, data) = await agent.answer(op, request, file, from: id)
                reply(code, data)
            }
        }
    }

    @MainActor func ended(_ session: UInt64) {
        (connection?.remoteObjectProxy as? any WindowLink)?.ended(session)
    }
}
