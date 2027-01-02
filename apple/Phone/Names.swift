import AuthenticationServices
import GluonCore

/// Where iOS keeps what it suggests above the keyboard.
protocol NameStore: Sendable {
    /// False while the owner has not turned on AutoFill from Gluon. Nothing can be changed then.
    func isEnabled() async -> Bool
    func replace(with all: [Suggestion]) async throws
    func removeAll() async throws
}

/// The only code that gives iOS names: sites and user names, never the name of an item and no secret. As on the Mac.
struct PhoneNames: NameStore {
    private var store: ASCredentialIdentityStore { .shared }
    func isEnabled() async -> Bool { await store.state().isEnabled }
    func replace(with all: [Suggestion]) async throws { try await store.replaceCredentialIdentities(all.map(Self.identity)) }
    func removeAll() async throws { try await store.removeAllCredentialIdentities() }

    static func identity(_ s: Suggestion) -> any ASCredentialIdentity {
        let (record, user) = (Record(s.item).text, s.user.isBlank ? String(localized: "No user name") : s.user)
        let site = ASCredentialServiceIdentifier(identifier: s.site, type: .URL)
        return switch s.kind {
        case .password: ASPasswordCredentialIdentity(serviceIdentifier: site, user: user, recordIdentifier: record)
        case .code: ASOneTimeCodeCredentialIdentity(serviceIdentifier: site, label: user, recordIdentifier: record)
        case .passkey(let credential, let handle):
            ASPasskeyCredentialIdentity(relyingPartyIdentifier: s.site, userName: user, credentialID: credential, userHandle: handle, recordIdentifier: record)
        }
    }
}
