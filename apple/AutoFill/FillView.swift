import GluonCore
import SwiftUI

struct FillView: View {
    let model: FillModel
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            TrialNotice()
            VStack(alignment: .leading, spacing: 14) {
                Text(model.headline).styled(.title, .semibold).accessibilityAddTraits(.isHeader)
                if let note = model.note { Text(note).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 12)
            Hairline()
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                SideButton(L("Cancel"), key: "esc", action: cancel).keyboardShortcut(.cancelAction)
                switch model.step {
                case .locked: MainButton(model.wanted == nil ? L("Open with Touch ID") : L("Open with Touch ID and Fill In"), "touchid", key: "↩") { model.fill() }.keyboardShortcut(.defaultAction)
                case .offer: MainButton(L("Make a Passkey"), key: "↩") { model.fill() }.keyboardShortcut(.defaultAction)
                case .stopped(let why) where why.canRetry: MainButton(L("Try Again"), key: "↩") { model.look() }.keyboardShortcut(.defaultAction)
                default: EmptyView()
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .styled(.body).background(Color.page)
        .frame(width: 460, height: 340)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .looking: waiting(L("Searching"))
        case .locked: Text(L("Gluon is locked.")).fixedSize(horizontal: false, vertical: true)
        case .choices(let choices):
            ScrollView {
                VStack(spacing: 0) {
                    Hairline()
                    ForEach(choices, id: \.self) { c in
                        Button { model.fill(c) } label: {
                            VStack(spacing: 0) {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: c.title)
                                        let more = (model.wanted == nil ? [c.passkey == nil ? L("password") : L("passkey")] : []) + (c.username.isEmpty ? [] : [c.username])
                                        if !more.isEmpty { Text(verbatim: more.joined(separator: gap)).help() }
                                    }
                                    .lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right").foregroundStyle(Color.soft)
                                }
                                .padding(.vertical, 8).contentShape(.rect)
                                Hairline()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        case .offer(let site, let user):
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: L("This makes a passkey for \(site) and saves it in Gluon as a new item. The items you have are not changed.")).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if !user.isEmpty { Text(verbatim: L("User name: \(user)")).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle) }
            }
        case .asking: waiting(L("Waiting for you to confirm. Please answer in the window that appeared"))
        case .stopped(let why): Text(why.message).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func waiting(_ text: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }.accessibilityElement(children: .combine)
    }
}
