import AppKit
import GluonCore
import SwiftUI

/// One field and one button. Must be replaced on every lock, because it holds what the owner typed.
struct LockView: View {
    let model: AppModel
    @State private var useCode = false
    @State private var text = ""
    @State private var visible = false
    @State private var capsLock = NSEvent.modifierFlags.contains(.capsLock)
    @State private var opening = false
    @State private var problem: Trouble?
    @State private var stuck = false

    private enum Trouble: Equatable {
        case cancelled
        case failed(String, String)
    }
    private static let cancelled = "取り消しました。もう一度押すか、パスワードを入れてください"
    private var byTouch: Bool { model.touchID && text.isEmpty && !useCode }
    private var title: String { opening ? "開いています…" : byTouch ? "Touch IDで開く" : useCode ? "復旧コードで開く" : "パスワードで開く" }

    var body: some View {
        if stuck {
            CannotOpenPage(model: model) { (stuck, useCode, text, problem) = (false, true, "", nil) } back: { stuck = false }
        } else { page }
    }

    private var page: some View {
        ScrollView {
            VStack(spacing: 0) {
                Mark(size: 56)
                Text("ロック中").styled(.title, .semibold).padding(.top, 14).accessibilityAddTraits(.isHeader)
                if model.touchLater { Text("今回はマスターパスワードで開いてください。次からはTouch IDも使えます。").help().multilineTextAlignment(.center).padding(.top, 8) }
                if let notice = model.notice {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "info.circle").foregroundStyle(Color.mark)
                        Text(notice).styled(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 14).accessibilityElement(children: .combine)
                }
                Group {
                    if useCode { CodeField(text: $text, first: true, submit: open) } else {
                        SecretField(prompt: "マスターパスワード", text: $text, shown: $visible, first: true, submit: open)
                    }
                }
                .padding(.top, 20).disabled(opening)
                if let hint { Text(hint).help().frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6) }
                MainButton(title, byTouch && !opening ? "touchid" : nil, key: opening ? nil : "↩", wide: true, busy: opening, action: open)
                    .disabled(text.isEmpty && !byTouch).padding(.top, 10)
                switch problem {
                case .cancelled: Text(Self.cancelled).help().padding(.top, 14).onAppear { announce(Self.cancelled) }
                case .failed(let title, let detail): Problem(title, detail).padding(.top, 14)
                case nil: EmptyView()
                }
                HStack(spacing: 20) {
                    TextButton(useCode ? "パスワードで開く" : "復旧コードで開く") { (useCode, text, problem) = (!useCode, "", nil) }
                    TextButton("開けないとき…") { (stuck, text) = (true, "") }
                }
                .disabled(opening).opacity(opening ? 0.4 : 1).padding(.top, 20)
            }
            .frame(width: 330).padding(.vertical, 24).frame(maxWidth: .infinity).containerRelativeFrame(.vertical) { h, _ in h }
        }
        .background(Color.page)
        .task(id: opening) { if !opening { await model.refreshTouchID() } }
        .task { await followCapsLock() }
    }

    private var hint: String? {
        if useCode { return nil }
        if visible, text.needsEye { return "日本語か全角などの文字が入っています" }
        return capsLock ? "Caps Lockがオンです" : nil
    }

    private func open() {
        guard !opening, byTouch || !text.isEmpty else { return }
        let (touch, typed) = (byTouch, text)
        let credential = useCode ? Credential.recoveryCode(typed) : .password(typed)
        if !useCode { text = "" }
        (opening, problem) = (true, nil)
        Task {
            do {
                if touch { try await model.unlockByTouch() } else { try await model.unlock(credential) }
                text = ""
            } catch {
                problem = Self.trouble(error, touch: touch, code: useCode, hint: typed.needsEye ? "" : .eyeHint)
                if error as? Failure != .codeMistyped { text = "" } // 74 characters are not typed again for one slip
            }
            opening = false
        }
    }

    private static func trouble(_ error: any Error, touch: Bool, code: Bool, hint: String) -> Trouble {
        let title = "開けませんでした"
        switch error as? Failure {
        case .notConfirmed where touch: return .cancelled
        case .unlockFailed:
            return .failed(title, "\(code ? "復旧コード" : "パスワード")が違うか、保管庫が壊れています。どちらかは、ここでは分かりません。何度間違えても中身は消えません。" + (code ? "" : hint))
        case .codeMistyped: return .failed(title, "復旧コードの打ち間違いです。もう一度見比べてください")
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
