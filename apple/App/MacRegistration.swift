import Foundation
import GluonCore
import ServiceManagement

struct MacRegistration: Registration {
    private let agent = SMAppService.agent(plistName: "com.quantum-box.gluon-dev.agent.plist")

    var status: Registered {
        switch agent.status {
        case .enabled: .yes
        case .requiresApproval: .waiting
        default: .no
        }
    }
    func register() throws { try agent.register() }
    func unregister() async throws { try await agent.unregister() }
    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// As the settings of the Mac list us.
let nameInSettings = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Gluon Dev"
