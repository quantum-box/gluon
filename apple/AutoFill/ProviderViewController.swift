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

    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier]) { start(.password, services) }
    override func prepareOneTimeCodeCredentialList(for services: [ASCredentialServiceIdentifier]) { start(.code, services) }

    /// Nothing is ever filled in without the owner.
    override func provideCredentialWithoutUserInteraction(for request: any ASCredentialRequest) { end(.userInteractionRequired) }

    /// Follows the silent one. We give macOS no names to suggest, so what it names is not trusted: only
    /// its page is used, and the owner chooses.
    override func prepareInterfaceToProvideCredential(for request: any ASCredentialRequest) {
        if request.type == .password {
            start(.password, [request.credentialIdentity.serviceIdentifier])
        } else if request.type == .oneTimeCode {
            start(.code, [request.credentialIdentity.serviceIdentifier])
        } else {
            end(.credentialIdentityNotFound)
        }
    }

    private func start(_ wanted: Wanted, _ services: [ASCredentialServiceIdentifier]) {
        model.start(wanted, FillClient.Page(services)) { [weak self] filled in
            guard let context = self?.extensionContext else { return }
            switch filled {
            case .password(let user, let password):
                context.completeRequest(withSelectedCredential: ASPasswordCredential(user: user, password: password))
            case .code(let code):
                context.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: code))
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
