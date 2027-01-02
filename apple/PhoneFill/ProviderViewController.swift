import AuthenticationServices
import GluonCore
import SwiftUI

/// What iOS calls when the owner wants Gluon to fill in or keep something in Safari or another app.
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

    /// The owner chose a name above the keyboard. Which page they are on is not told, only the site that was saved.
    override func prepareInterfaceToProvideCredential(for request: any ASCredentialRequest) {
        let page = PhoneVault.Page([request.credentialIdentity.serviceIdentifier])
        let item = request.credentialIdentity.recordIdentifier.flatMap(Record.init(text:))?.item
        if request.type == .password {
            start(.fill(.password, page), item: item)
        } else if request.type == .oneTimeCode {
            start(.fill(.code, page), item: item)
        } else if request.type == .passkeyAssertion, let key = request as? ASPasskeyCredentialRequest, let id = key.credentialIdentity as? ASPasskeyCredentialIdentity {
            start(.signIn(.init(site: id.relyingPartyIdentifier, hash: key.clientDataHash, allowed: [id.credentialID]), orAt: nil), item: item)
        } else {
            end(.credentialIdentityNotFound)
        }
    }

    override func prepareInterfaceForUserChoosingTextToInsert() { start(.insert) }

    // MARK: Saving

    /// Nothing is ever made or saved without the owner.
    override func performWithoutUserInteractionIfPossible(passkeyRegistration: ASPasskeyCredentialRequest) { end(.userInteractionRequired) }

    /// Whatever the site says about checking the owner: we always do. Extensions of WebAuthn are not
    /// answered, as a site must expect.
    override func prepareInterface(forPasskeyRegistration request: any ASCredentialRequest) {
        guard let key = request as? ASPasskeyCredentialRequest, let id = key.credentialIdentity as? ASPasskeyCredentialIdentity else { return end(.failed) }
        // No algorithms at all means, in WebAuthn, that the site takes the usual two.
        let algorithms = key.supportedAlgorithms.isEmpty ? [.ES256] : key.supportedAlgorithms
        start(.create(.init(
            site: id.relyingPartyIdentifier, userName: id.userName, userHandle: id.userHandle,
            excluded: (key.excludedCredentials ?? []).map(\.credentialID), algorithms: algorithms.map(\.rawValue)
        )), key.clientDataHash)
    }

    @available(iOS 26.2, *)
    override func performWithoutUserInteractionIfPossible(savePasswordRequest r: ASSavePasswordRequest) {
        // Told a second time, after the owner has already agreed.
        if FillModel.isSaved(.init(r)) { extensionContext.completeSavePasswordRequest() } else { end(.userInteractionRequired) }
    }
    @available(iOS 26.2, *)
    override func prepareInterface(for r: ASSavePasswordRequest) { start(.save(.init(r))) }

    /// Needs no vault, so nobody is asked. iOS shows them to the owner, and asks to save the one that is taken.
    @available(iOS 26.2, *)
    override func performWithoutUserInteraction(generatePasswordsRequest r: ASGeneratePasswordsRequest) {
        let rules = PasswordRules(r.passwordFieldPasswordRules ?? r.confirmPasswordFieldPasswordRules ?? r.passwordRulesFromQuirks ?? "")
        var all = [ASGeneratedPassword(kind: .strong, value: rules.password())]
        if let plain = rules.password(symbols: false) { all.append(ASGeneratedPassword(kind: .alphanumeric, value: plain)) }
        if let words = try? PhoneVault.words(), rules.allows(words) { all.append(ASGeneratedPassword(kind: .passphrase, value: words)) }
        extensionContext.completeGeneratePasswordRequest(results: all)
    }

    /// `hash` is what the browser wants to see again with a new passkey.
    private func start(_ request: FillModel.Ask, _ hash: Data = Data(), item: Data? = nil) {
        model.start(request, item: item) { [weak self] filled in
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
            case .created(let n, let credential, let attestation):
                context.completeRegistrationRequest(using: ASPasskeyRegistrationCredential(
                    relyingParty: n.site, clientDataHash: hash, credentialID: credential, attestationObject: attestation))
            case .excluded:
                self?.end(.matchedExcludedCredential)
            case .saved:
                if #available(iOS 26.2, *) { context.completeSavePasswordRequest() }
            case .text(let text):
                context.completeRequest(withTextToInsert: text)
            }
        }
    }

    private func end(_ why: ASExtensionError.Code) {
        model.leave()
        extensionContext.cancelRequest(withError: ASExtensionError(why))
    }
}

@available(iOS 26.2, *)
private extension FillModel.Typed {
    init(_ r: ASSavePasswordRequest) {
        let page = PhoneVault.Page([r.serviceIdentifier])
        let host: String? = switch page {
        case .address(let a): URL(string: a)?.host()
        case .host(let h): h
        case nil: r.serviceIdentifier.displayName
        }
        let name = [r.title, host, r.serviceIdentifier.identifier].compactMap(\.self).first { !$0.isBlank } ?? ""
        self.init(page: page, name: name, user: r.credential.user, password: r.credential.password, visit: r.sessionID)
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
