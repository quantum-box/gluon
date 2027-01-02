import AppKit
import GluonCore
import SwiftUI

/// One field and one button. Must be replaced on every lock, because it holds what the owner typed.
struct LockView: View {
    let model: AppModel
    /// For the small search. That one asks for Touch ID at once, and leaves what is rare to the window.
    var openGluon: (() -> Void)?
    @State private var useCode = false
    @State private var text = ""
    @State private var visible = false
    @State private var capsLock = NSEvent.modifierFlags.contains(.capsLock)
    @State private var opening = false
    @State private var problem: Trouble?
    @State private var stuck = false
    /// While macOS asks for the passkey. Its window may be hidden, or not come up at all.
    @State private var asking: Task<Void, Never>?

    private enum Trouble: Equatable {
        case cancelled
        case failed(String, String)
    }
    private static var cancelled: String { L("Canceled. Press again, or enter your password") }
    private var byTouch: Bool { model.touchID && text.isEmpty && !useCode }
    /// Only where the password would be needed otherwise. The small search would go away under macOS's window for it.
    private var byPasskey: Bool { !byTouch && openGluon == nil && model.passkeys != nil && model.ownPasskey.asks != nil && text.isEmpty && !useCode }
    private var title: String { opening ? L("Opening…") : byTouch ? L("Open with Touch ID") : byPasskey ? L("Open with Passkey") : useCode ? L("Open with Recovery Code") : L("Open with Password") }

    var body: some View {
        if stuck {
            CannotOpenPage(model: model) { (stuck, useCode, text, problem) = (false, true, "", nil) } back: { stuck = false }
        } else { page }
    }

    private var page: some View {
        GeometryReader { g in
            ScrollView {
                VStack(spacing: 0) {
                    Mark(size: 56)
                    Text(L("Locked")).styled(.title, .semibold).padding(.top, 14).accessibilityAddTraits(.isHeader)
                    if model.touchLater { Text(openGluon == nil && model.ownPasskey.asks != nil ? L("Please open it with your passkey or your master password this time. After that, you can also use Touch ID.") : L("Please open it with your master password this time. After that, you can also use Touch ID.")).help().multilineTextAlignment(.center).padding(.top, 8) }
                    if let notice = model.notice {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "info.circle").foregroundStyle(Color.mark)
                            Text(notice).styled(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 14).accessibilityElement(children: .combine)
                    }
                    Group {
                        if useCode { CodeField(text: $text, first: true, submit: open) } else {
                            SecretField(prompt: L("Master password"), text: $text, shown: $visible, first: true, submit: open)
                        }
                    }
                    .padding(.top, 20).disabled(opening)
                    if let hint { Text(hint).help().frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6) }
                    MainButton(title, opening ? nil : byTouch ? "touchid" : byPasskey ? "person.badge.key" : nil, key: opening ? nil : "↩", wide: true, busy: opening, action: open)
                        .disabled(text.isEmpty && !byTouch && !byPasskey).padding(.top, 10)
                    switch problem {
                    case .cancelled: Text(Self.cancelled).help().padding(.top, 14).onAppear { announce(Self.cancelled) }
                    case .failed(let title, let detail): Problem(title, detail).padding(.top, 14)
                    case nil: EmptyView()
                    }
                    if let asking { TextButton(L("Cancel")) { asking.cancel() }.padding(.top, 20) } else {
                        HStack(spacing: 20) {
                            TextButton(useCode ? L("Open with Password") : L("Open with Recovery Code")) { (useCode, text, problem) = (!useCode, "", nil) }
                            if let openGluon { TextButton(L("Open Gluon"), action: openGluon) } else {
                                TextButton(L("If You Cannot Open It…")) { (stuck, text) = (true, "") }
                            }
                        }
                        .disabled(opening).opacity(opening ? 0.4 : 1).padding(.top, 20)
                    }
                }
                .frame(width: 330).padding(.vertical, 24).frame(maxWidth: .infinity, minHeight: g.size.height) // in the middle, and longer texts scroll
            }
        }
        .background(Color.page)
        .task(id: opening) { if !opening { await model.refreshTouchID() } }
        .task { await followCapsLock() }
        .task {
            guard openGluon != nil else { return }
            await model.refreshTouchID()
            if byTouch { open() }
        }
    }

    private var hint: String? {
        if useCode { return nil }
        if visible, text.needsEye { return L("It contains characters such as Japanese ones") }
        return capsLock ? L("Caps Lock is on") : nil
    }

    private func open() {
        guard !opening, byTouch || byPasskey || !text.isEmpty else { return }
        let (touch, passkey, typed) = (byTouch, byPasskey, text)
        let credential = useCode ? Credential.recoveryCode(typed) : .password(typed)
        if !useCode { text = "" }
        (opening, problem) = (true, nil)
        let task = Task {
            do {
                if touch { try await model.unlockByTouch() } else if passkey { try await model.unlockByPasskey() } else { try await model.unlock(credential) }
                text = ""
            } catch {
                problem = Self.trouble(error, touch: touch, passkey: passkey, code: useCode, hint: typed.needsEye ? "" : .eyeHint)
                if error as? Failure != .codeMistyped { text = "" } // 74 characters are not typed again for one slip
            }
            (opening, asking) = (false, nil)
        }
        if passkey { asking = task }
    }

    private static func trouble(_ error: any Error, touch: Bool, passkey: Bool, code: Bool, hint: String) -> Trouble {
        let title = L("It could not be opened")
        switch error as? Failure {
        case .notConfirmed where touch || passkey: return .cancelled
        case .unlockFailed where passkey:
            return .failed(title, L("The passkey does not open it, or the vault is damaged. Open it with your master password. Then remove the passkey in the settings, and add a new one."))
        case .unlockFailed:
            return .failed(title, code ? L("The recovery code is wrong, or the vault is damaged. It is not known here which of the two it is. Your data is not deleted, however often you get it wrong.")
                : sentences(L("The password is wrong, or the vault is damaged. It is not known here which of the two it is. Your data is not deleted, however often you get it wrong."), hint))
        case .codeMistyped: return .failed(title, L("The recovery code has a typing mistake. Please compare it once more"))
        default: return .failed(title, AppModel.describe(error))
        }
    }

    private func followCapsLock() async {
        let (changes, more) = AsyncStream<Bool>.makeStream()
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
            more.yield($0.modifierFlags.contains(.capsLock))
            return $0
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        for await on in changes { capsLock = on }
    }
}
