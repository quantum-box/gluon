import AppKit
import AuthenticationServices

/// Asks the agent to show Touch ID while Safari's sheet is open. Fills only a dummy.
final class ProviderViewController: ASCredentialProviderViewController {
    private let label = NSTextField(wrappingLabelWithString: "")

    override func loadView() {
        let go = NSButton(title: "Touch IDで入力", target: self, action: #selector(fill))
        let stop = NSButton(title: "キャンセル", target: self, action: #selector(cancel))
        let stack = NSStackView(views: [label, go, stop])
        stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.frame = NSRect(x: 0, y: 0, width: 380, height: 180)
        view = stack
    }

    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier]) {
        // Shows exactly what Safari says about the page: does it tell http from https?
        let page = services.map { "\($0.type == .URL ? "URL" : "domain"): \($0.identifier)" }.joined(separator: "\n")
        Task { @MainActor in label.stringValue = page + "\n" + (await ask { $0.hello($1) }) }
    }

    @objc private func fill() {
        Task { @MainActor in
            let answer = await ask { $0.unlock("ダミーのパスワードを入力", $1) }
            label.stringValue = answer
            guard answer.hasPrefix("OK") else { return }
            extensionContext.completeRequest(withSelectedCredential: ASPasswordCredential(user: "check-user", password: "dummy-not-secret"))
        }
    }

    @objc private func cancel() {
        extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled))
    }
}
