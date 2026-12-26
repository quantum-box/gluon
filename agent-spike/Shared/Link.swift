import Foundation

@objc protocol Check {
    /// Every answer is a line of text for the owner to read.
    func hello(_ reply: @escaping (String) -> Void)
    func keychain(_ reply: @escaping (String) -> Void)
    func enroll(_ reply: @escaping (String) -> Void)
    func unlock(_ purpose: String, _ reply: @escaping (String) -> Void)
}

let team = Bundle.main.object(forInfoDictionaryKey: "SpikeTeam") as? String ?? ""
let service = "\(team).com.quantum-box.gluon-dev.check"

func requirement(_ identifiers: [String]) -> String {
    let names = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
    return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (\(names)) and info[CFBundleVersion] >= \"1\""
}

/// Asks the agent one question. Refuses to talk to anything that is not our agent.
func ask(_ question: @escaping (Check, @escaping (String) -> Void) -> Void) async -> String {
    let c = NSXPCConnection(machServiceName: service)
    c.remoteObjectInterface = NSXPCInterface(with: Check.self)
    c.setCodeSigningRequirement(requirement(["com.quantum-box.gluon-dev.agent"]))
    c.activate()
    defer { c.invalidate() }
    return await withCheckedContinuation { done in
        let proxy = c.remoteObjectProxyWithErrorHandler { done.resume(returning: "NG 接続できません: \($0.localizedDescription)") }
        question(proxy as! Check) { done.resume(returning: $0) }
    }
}
