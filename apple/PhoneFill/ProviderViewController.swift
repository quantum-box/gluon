import AuthenticationServices
import GluonCore
import SwiftUI

/// What iOS calls when the owner wants Gluon to fill in something in Safari or another app.
final class ProviderViewController: ASCredentialProviderViewController {
    private let model = FillModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let inside = UIHostingController(rootView: FillView(model: model) { [weak self] in self?.end(.userCanceled) })
        addChild(inside)
        inside.view.frame = view.bounds
        inside.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(inside.view)
        inside.didMove(toParent: self)
        NotificationCenter.default.addObserver(self, selector: #selector(hidden), name: .NSExtensionHostDidEnterBackground, object: nil)
    }
    /// Nobody sees the open list any more, and the app may want the vault.
    @objc private func hidden() { end(.userCanceled) }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.leave()
    }

    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier]) { start(.fill(.password, .init(services))) }
    override func prepareOneTimeCodeCredentialList(for services: [ASCredentialServiceIdentifier]) { start(.fill(.code, .init(services))) }
    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier], requestParameters p: ASPasskeyCredentialRequestParameters) {
        start(.signIn(.init(site: p.relyingPartyIdentifier, hash: p.clientDataHash, allowed: p.allowedCredentials), orAt: .init(services)))
    }

    /// Nothing is ever filled in or signed without the owner.
    override func provideCredentialWithoutUserInteraction(for request: any ASCredentialRequest) { end(.userInteractionRequired) }

    /// For one that iOS names itself. We give iOS no names, so the owner still chooses here.
    override func prepareInterfaceToProvideCredential(for request: any ASCredentialRequest) {
        let page = PhoneVault.Page([request.credentialIdentity.serviceIdentifier])
        if request.type == .password {
            start(.fill(.password, page))
        } else if request.type == .oneTimeCode {
            start(.fill(.code, page))
        } else if request.type == .passkeyAssertion, let key = request as? ASPasskeyCredentialRequest, let id = key.credentialIdentity as? ASPasskeyCredentialIdentity {
            start(.signIn(.init(site: id.relyingPartyIdentifier, hash: key.clientDataHash, allowed: [id.credentialID]), orAt: nil))
        } else {
            end(.credentialIdentityNotFound)
        }
    }

    private func start(_ request: FillModel.Ask) {
        model.start(request) { [weak self] filled in
            guard let context = self?.extensionContext else { return }
            switch filled {
            case .password(let user, let password):
                context.completeRequest(withSelectedCredential: ASPasswordCredential(user: user, password: password))
            case .code(let code):
                context.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: code))
            case .signedIn(let s, let credential, let signed):
                context.completeAssertionRequest(using: ASPasskeyAssertionCredential(
                    userHandle: signed.userHandle, relyingParty: s.site, signature: signed.signature, clientDataHash: s.hash,
                    authenticatorData: signed.authenticatorData, credentialID: credential))
            }
        }
    }

    private func end(_ why: ASExtensionError.Code) {
        model.leave()
        extensionContext.cancelRequest(withError: ASExtensionError(why))
    }
}

extension PhoneVault.Page {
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
