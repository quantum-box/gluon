import AppKit
import AuthenticationServices
import CryptoKit
import LocalAuthentication
import os

// Dummy data only. Logs record which entry point ran, never credential values.
final class ProviderViewController: ASCredentialProviderViewController {
    private let log = Logger(subsystem: "com.quantum-box.autofill-spike", category: "provider")
    private let label = NSTextField(labelWithString: "")
    private var action: (() -> Void)?

    override func loadView() {
        let ok = NSButton(title: "本人確認して入力", target: self, action: #selector(confirm))
        let cancel = NSButton(title: "キャンセル", target: self, action: #selector(cancelTapped))
        let stack = NSStackView(views: [label, ok, cancel])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.frame = NSRect(x: 0, y: 0, width: 360, height: 170)
        view = stack
    }

    // MARK: Entry points

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        log.notice("entry=password-list services=\(serviceIdentifiers.count)")
        ask("ダミーのパスワード") { [weak self] in self?.completePassword() }
    }

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier],
                                        requestParameters: ASPasskeyCredentialRequestParameters) {
        log.notice("entry=passkey-list")
        ask("ダミーのパスキー") { [weak self] in
            self?.completeAssertion(rpID: requestParameters.relyingPartyIdentifier,
                                    hash: requestParameters.clientDataHash)
        }
    }

    override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        log.notice("entry=otp-list")
        ask("ダミーのワンタイムコード") { [weak self] in self?.completeCode() }
    }

    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        // Always force the interactive path so nothing is released without verification.
        log.notice("entry=silent type=\(credentialRequest.type.rawValue)")
        fail(.userInteractionRequired)
    }

    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        log.notice("entry=interactive type=\(credentialRequest.type.rawValue)")
        switch credentialRequest {
        case let request as ASPasskeyCredentialRequest:
            guard let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else {
                return fail(.credentialIdentityNotFound)
            }
            ask("ダミーのパスキー") { [weak self] in
                self?.completeAssertion(rpID: identity.relyingPartyIdentifier, hash: request.clientDataHash)
            }
        case is ASOneTimeCodeCredentialRequest:
            ask("ダミーのワンタイムコード") { [weak self] in self?.completeCode() }
        default:
            ask("ダミーのパスワード") { [weak self] in self?.completePassword() }
        }
    }

    override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        log.notice("entry=passkey-registration")
        guard let request = registrationRequest as? ASPasskeyCredentialRequest,
              let identity = request.credentialIdentity as? ASPasskeyCredentialIdentity else {
            return fail(.failed)
        }
        ask("ダミーのパスキーを作成") { [weak self] in self?.completeRegistration(identity, hash: request.clientDataHash) }
    }

    // MARK: Completion

    private func completePassword() {
        extensionContext.completeRequest(
            withSelectedCredential: ASPasswordCredential(user: "spike-user", password: "dummy-password-not-secret"),
            completionHandler: nil)
        log.notice("completed=password")
    }

    private func completeCode() {
        extensionContext.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: "123456"))
        log.notice("completed=otp")
    }

    private func completeRegistration(_ identity: ASPasskeyCredentialIdentity, hash: Data) {
        guard identity.relyingPartyIdentifier == "localhost" else { return fail(.failed) }
        let key = P256.Signing.PrivateKey()
        let credentialID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        // Test key for localhost only, so plain container storage is acceptable here.
        UserDefaults.standard.set(["key": key.rawRepresentation, "id": credentialID, "user": identity.userHandle],
                                  forKey: "dummy-passkey")

        let point = key.publicKey.rawRepresentation
        var cose = Data([0xA5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20])
        cose += point.prefix(32)
        cose += Data([0x22, 0x58, 0x20])
        cose += point.suffix(32)

        var authData = authenticatorData(rpID: identity.relyingPartyIdentifier, flags: 0x5D)
        authData += Data(count: 16) // AAGUID
        authData += Data([0x00, UInt8(credentialID.count)])
        authData += credentialID
        authData += cose

        var attestation = Data([0xA3, 0x63]) + Data("fmt".utf8)
        attestation += Data([0x64]) + Data("none".utf8)
        attestation += Data([0x67]) + Data("attStmt".utf8) + Data([0xA0])
        attestation += Data([0x68]) + Data("authData".utf8)
        attestation += Data([0x58, UInt8(authData.count)]) + authData

        let stored = ASPasskeyCredentialIdentity(relyingPartyIdentifier: identity.relyingPartyIdentifier,
                                                 userName: identity.userName, credentialID: credentialID,
                                                 userHandle: identity.userHandle, recordIdentifier: "dummy-passkey")
        let credential = ASPasskeyRegistrationCredential(relyingParty: identity.relyingPartyIdentifier,
                                                         clientDataHash: hash, credentialID: credentialID,
                                                         attestationObject: attestation)
        Task { @MainActor in
            do { try await ASCredentialIdentityStore.shared.saveCredentialIdentities([stored]) }
            catch { log.error("identity-save-failed") }
            await extensionContext.completeRegistrationRequest(using: credential)
            log.notice("completed=passkey-registration")
        }
    }

    private func completeAssertion(rpID: String, hash: Data) {
        guard rpID == "localhost",
              let saved = UserDefaults.standard.dictionary(forKey: "dummy-passkey"),
              let raw = saved["key"] as? Data, let id = saved["id"] as? Data, let user = saved["user"] as? Data,
              let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) else {
            return fail(.credentialIdentityNotFound)
        }
        let authData = authenticatorData(rpID: rpID, flags: 0x1D)
        guard let signature = try? key.signature(for: authData + hash) else { return fail(.failed) }
        extensionContext.completeAssertionRequest(using: ASPasskeyAssertionCredential(
            userHandle: user, relyingParty: rpID, signature: signature.derRepresentation,
            clientDataHash: hash, authenticatorData: authData, credentialID: id))
        log.notice("completed=passkey-assertion")
    }

    private func authenticatorData(rpID: String, flags: UInt8) -> Data {
        Data(SHA256.hash(data: Data(rpID.utf8))) + Data([flags, 0, 0, 0, 0])
    }

    // MARK: UI

    private func ask(_ text: String, then action: @escaping () -> Void) {
        _ = view
        label.stringValue = text
        self.action = action
    }

    @objc private func confirm() {
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "ダミーの値を入力") { [weak self] ok, _ in
            DispatchQueue.main.async {
                self?.log.notice("verified=\(ok)")
                if ok { self?.action?() } else { self?.fail(.userCanceled) }
            }
        }
    }

    @objc private func cancelTapped() { fail(.userCanceled) }

    private func fail(_ code: ASExtensionError.Code) {
        extensionContext.cancelRequest(withError: ASExtensionError(code))
    }
}
