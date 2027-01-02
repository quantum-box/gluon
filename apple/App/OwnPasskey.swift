import AppKit
import AuthenticationServices
import CryptoKit
import GluonCore
import SwiftUI

/// The owner's passkey for Gluon itself, made and asked for by macOS. It lies in Apple's Passwords or another app, never
/// in Gluon. The PRF extension of WebAuthn makes the secret from it, which goes to the agent and is kept nowhere.
@MainActor final class SystemPasskeys: NSObject, PasskeySheet {
    private enum Answer { case made(Data, good: Bool), secret(Data) }
    private var waiting: CheckedContinuation<Answer, any Error>?
    private var controller: ASAuthorizationController?

    private static func random(_ size: SymmetricKeySize) -> Data { SymmetricKey(size: size).bytes }

    func make(for domain: String) async throws -> Data {
        // Each Mac has one of its own. With the same user ID, a new one would take the place of another Mac's.
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: domain).createCredentialRegistrationRequest(
            challenge: Self.random(.bits256), name: Host.current().localizedName ?? "Mac", userID: Self.random(.bits128))
        request.userVerificationPreference = .required
        request.prf = .checkForSupport
        guard case .made(let passkey, let good) = try await perform(request) else { throw Failure.passkeyUnavailable }
        guard good else { throw Failure.passkeyUseless }
        return passkey
    }

    func answer(of passkey: Data, for domain: String, to salt: Data) async throws -> Data {
        // Nobody checks the signature, so the challenge is of no use. What counts is the secret.
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: domain).createCredentialAssertionRequest(challenge: Self.random(.bits256))
        request.allowedCredentials = [ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: passkey)]
        // Always the same: a passkey answers differently to the same salt when the owner was not verified.
        request.userVerificationPreference = .required
        request.prf = .inputValues(.init(saltInput1: salt), perCredentialInputValues: nil)
        guard case .secret(let secret) = try await perform(request) else { throw Failure.passkeyUnavailable }
        guard secret.count == 32 else { throw Failure.passkeyUseless }
        return secret
    }

    private func perform(_ request: ASAuthorizationRequest) async throws -> Answer {
        guard waiting == nil else { throw Failure.promptOpen }
        let c = ASAuthorizationController(authorizationRequests: [request])
        (c.delegate, c.presentationContextProvider, controller) = (self, self, c)
        return try await withCheckedThrowingContinuation {
            waiting = $0
            c.performRequests()
        }
    }
    private func end(_ result: Result<Answer, any Error>) {
        let one = waiting
        (waiting, controller) = (nil, nil)
        one?.resume(with: result)
    }
}

extension SystemPasskeys: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { NSApplication.shared.keyWindow ?? NSApplication.shared.mainWindow ?? ASPresentationAnchor() }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        switch authorization.credential {
        case let c as ASAuthorizationPlatformPublicKeyCredentialRegistration: end(.success(.made(c.credentialID, good: c.prf?.isSupported == true)))
        case let c as ASAuthorizationPlatformPublicKeyCredentialAssertion: end(.success(.secret(c.prf?.first.bytes ?? Data())))
        default: end(.failure(Failure.passkeyUnavailable))
        }
    }
    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        end(.failure((error as? ASAuthorizationError)?.code == .canceled ? Failure.notConfirmed : .passkeyUnavailable))
    }
}

private extension SymmetricKey {
    var bytes: Data { withUnsafeBytes { Data($0) } }
}

/// In the settings for locking, if this build can have a passkey.
struct PasskeySettings: View {
    let model: AppModel
    @State private var adding = false
    @State private var asking: Asking

    init(model: AppModel) {
        self.model = model
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Section {
            LabeledContent {
                if model.ownPasskey.asks == nil {
                    Button(L("Add a Passkey…")) { adding = true }.disabled(asking.waiting || model.phase != .open)
                } else {
                    Button(L("Remove")) {
                        Task {
                            if await asking.quietly({ try await model.removeOwnPasskey() }) { asking.say(L("The passkey no longer opens Gluon. You can now delete it in the Passwords app")) }
                        }
                    }.disabled(asking.waiting).accessibilityLabel(L("Remove the passkey for Gluon"))
                }
            } label: {
                Text(L("Open with a passkey"))
                if model.ownPasskey.asks == nil, model.phase != .open { Text(L("To add one, unlock the vault first.")) }
            }
            Text(L("The passkey opens Gluon on this Mac without your master password, also after a restart. Your master password keeps working.")).help()
            Text(L("If you keep the passkey in Apple’s Passwords, whoever knows the login password of this Mac can also open Gluon with it.")).help()
        } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        .sheet(isPresented: $adding) { AddPasskeySheet(model: model).guarded() }
    }
}

struct AddPasskeySheet: View {
    let model: AppModel
    @State private var password = ""
    @State private var problem: Trouble?
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: L("Add a passkey for Gluon"), width: 460) {
            Text(L("Enter your master password. Then macOS asks you twice: where to keep the new passkey, and to use it once.")).fixedSize(horizontal: false, vertical: true)
            SecretField(prompt: L("Current master password"), text: $password, first: true, submit: add).disabled(busy)
            if let problem { Problem(problem) }
            Text(L("Keep it in Apple’s Passwords, not in Gluon. What is inside Gluon cannot open Gluon.")).help()
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            MainButton(L("Continue"), key: "↩", busy: busy, action: add).disabled(busy || password.isEmpty)
        }
        .quittable(!busy)
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func add() {
        guard !busy, !password.isEmpty else { return }
        let typed = password
        (busy, password, problem) = (true, "", nil)
        Task {
            defer { busy = false }
            do {
                try await model.addOwnPasskey(password: typed)
                dismiss()
            } catch {
                let why = switch error as? Failure {
                case .unlockFailed: L("The password is wrong.")
                case .notConfirmed: L("You closed the question of macOS. If a new passkey is already in the Passwords app, you can delete it.")
                default: sentences(AppModel.describe(error))
                }
                problem = Trouble(L("The passkey was not added"), why)
            }
        }
    }
}
