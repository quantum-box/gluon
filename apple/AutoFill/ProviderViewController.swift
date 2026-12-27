import AuthenticationServices
import GluonCore
import SwiftUI

/// What macOS calls when the owner wants Gluon to fill in something. Holds no vault and asks for no
/// Touch ID: the agent does both.
class ProviderViewController: ASCredentialProviderViewController {
    private(set) lazy var model = FillModel { [unowned self] in connect() }

    func connect() -> FillClient { FillClient(as: .autofill) }

    override func loadView() {
        view = NSHostingView(rootView: FillView(model: model) { [weak self] in self?.end(.userCanceled) })
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        model.leave()
    }

    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier]) { start(.fill(.password, .init(services))) }
    override func prepareOneTimeCodeCredentialList(for services: [ASCredentialServiceIdentifier]) { start(.fill(.code, .init(services))) }
    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier], requestParameters p: ASPasskeyCredentialRequestParameters) {
        start(.signIn(.init(site: p.relyingPartyIdentifier, hash: p.clientDataHash, allowed: p.allowedCredentials), orAt: .init(services)))
    }

    /// Nothing is ever filled in, signed or made without the owner.
    override func provideCredentialWithoutUserInteraction(for request: any ASCredentialRequest) { end(.userInteractionRequired) }
    override func performWithoutUserInteractionIfPossible(passkeyRegistration: ASPasskeyCredentialRequest) { end(.userInteractionRequired) }

    /// Follows the silent one. We give macOS no names to suggest, so what it names is not trusted: only
    /// its page is used, and the owner chooses.
    override func prepareInterfaceToProvideCredential(for request: any ASCredentialRequest) {
        if request.type == .password {
            start(.fill(.password, .init([request.credentialIdentity.serviceIdentifier])))
        } else if request.type == .oneTimeCode {
            start(.fill(.code, .init([request.credentialIdentity.serviceIdentifier])))
        } else if request.type == .passkeyAssertion, let (key, id) = Self.passkey(request) {
            start(.signIn(.init(site: id.relyingPartyIdentifier, hash: key.clientDataHash, allowed: [id.credentialID]), orAt: nil))
        } else {
            end(.credentialIdentityNotFound)
        }
    }

    /// Whatever the site says about checking the owner: we always do. Extensions of WebAuthn are not
    /// answered, as a site must expect.
    override func prepareInterface(forPasskeyRegistration request: any ASCredentialRequest) {
        guard request.type == .passkeyRegistration, let (key, id) = Self.passkey(request) else { return end(.failed) }
        start(.create(.init(
            site: id.relyingPartyIdentifier, userName: id.userName, userHandle: id.userHandle,
            excluded: (key.excludedCredentials ?? []).map(\.credentialID), algorithms: key.supportedAlgorithms.map(\.rawValue)
        )), key.clientDataHash)
    }

    private static func passkey(_ r: any ASCredentialRequest) -> (ASPasskeyCredentialRequest, ASPasskeyCredentialIdentity)? {
        guard let key = r as? ASPasskeyCredentialRequest, let id = key.credentialIdentity as? ASPasskeyCredentialIdentity else { return nil }
        return (key, id)
    }

    /// `hash` is what the browser wants to see again with a new passkey.
    func start(_ request: FillModel.Ask, _ hash: Data = Data()) {
        model.start(request) { [weak self] filled in
            guard let context = self?.extensionContext else { return }
            switch filled {
            case .password(let user, let password):
                context.completeRequest(withSelectedCredential: ASPasswordCredential(user: user, password: password))
            case .code(let code):
                context.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: code))
            case .signedIn(let l, let s):
                context.completeAssertionRequest(using: ASPasskeyAssertionCredential(
                    userHandle: s.userHandle, relyingParty: l.site, signature: s.signature, clientDataHash: l.hash,
                    authenticatorData: s.authenticatorData, credentialID: s.credential))
            case .created(let new, let credential, let attestation):
                context.completeRegistrationRequest(using: ASPasskeyRegistrationCredential(
                    relyingParty: new.site, clientDataHash: hash, credentialID: credential, attestationObject: attestation))
            case .excluded:
                self?.end(.matchedExcludedCredential)
            }
        }
    }

    private func end(_ why: ASExtensionError.Code) {
        model.leave()
        extensionContext.cancelRequest(withError: ASExtensionError(why))
    }
}

extension FillClient.Page {
    /// The first is the most specific. Passed on as it is: only the vault reads it.
    init?(_ services: [ASCredentialServiceIdentifier]) {
        guard let s = services.first else { return nil }
        if s.type == .URL {
            self = .address(s.identifier)
        } else if s.type == .domain {
            self = .host(s.identifier)
        } else {
            return nil // an app without a page
        }
    }
}
