import Foundation
import Security

/// How every program asks the agent. The numbers and messages are those of `Op`, `AgentOp`, `FillOp` and
/// `CliOp`.
/// Which of them count depends on who is connected.
@objc package protocol AgentLink {
    /// Replies with 0 and a message, or with the number of a `Failure` and nothing.
    func send(_ op: UInt32, _ request: Data, _ file: FileHandle?, _ reply: @escaping @Sendable (Int32, Data) -> Void)
}

/// What the agent tells the app.
@objc package protocol WindowLink {
    func ended(_ session: UInt64)
    /// By another program, for example to fill in a page.
    func opened()
    /// By another program, which saved something in the open vault.
    func changed()
    /// The owner chose them in the menu bar.
    func showSettings()
}

/// As in vault-service.
package let messageMax = 5 * 1024 * 1024

/// The programs that talk to each other. Each one names exactly which other it accepts.
package enum Program: String, Sendable {
    case app = "com.quantum-box.gluon-dev"
    case agent = "com.quantum-box.gluon-dev.agent"
    /// The extension that Safari and other apps call through macOS.
    case autofill = "com.quantum-box.gluon-dev.autofill"
    /// Started by Chrome for our extension there.
    case chromeHost = "com.quantum-box.gluon-dev.chrome-host"
    /// The command `vlt`, started by the owner or by any program.
    case cli = "com.quantum-box.gluon-dev.cli"

    /// Each kind of client has a service of its own, so that each listener lets in exactly one program.
    private var service: String? {
        switch self {
        case .app: "admin"
        case .autofill: "fill"
        case .chromeHost: "browser"
        case .cli: "cli"
        case .agent: nil
        }
    }
    package func service(team: String) -> String? { service.map { "\(team).\(Program.app.rawValue).\($0)" } }

    /// Dummy data only: a build for real secrets must also require a Developer ID certificate.
    package func requirement(team: String) -> String {
        """
        anchor apple generic and certificate leaf[subject.OU] = "\(team)" and identifier "\(rawValue)" \
        and info[CFBundleVersion] >= "1" and !(entitlement["com.apple.security.get-task-allow"] exists)
        """
    }
}

/// What this running program was signed as. Nobody can set it from outside, unlike a setting or a file.
package enum Identity {
    /// Nil for a build without an Apple account. Such a build must not hold or ask for any secret.
    package static let team: String? = {
        var code: SecCode?, file: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return team
    }()

    package static func holds(keychainGroup: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return (SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String])?.contains(keychainGroup) ?? false
    }

    package static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }
}

extension Data {
    /// Takes the bytes over and wipes them, here and in the new data when it is freed.
    package init(wiping bytes: consuming [UInt8]) {
        let n = bytes.count
        let room = UnsafeMutableRawPointer.allocate(byteCount: Swift.max(n, 1), alignment: 1)
        bytes.withUnsafeMutableBytes { b in
            if let from = b.baseAddress { room.copyMemory(from: from, byteCount: n) }
            memset_s(b.baseAddress, b.count, 0, b.count)
        }
        self.init(bytesNoCopy: room, count: n, deallocator: .custom { p, _ in
            memset_s(p, n, 0, n)
            p.deallocate()
        })
    }
}
