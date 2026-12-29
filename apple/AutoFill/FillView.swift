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
                SideButton("やめる", key: "esc", action: cancel).keyboardShortcut(.cancelAction)
                switch model.step {
                case .locked: MainButton(model.wanted == nil ? "Touch IDで開く" : "Touch IDで開いて入力", "touchid", key: "↩") { model.fill() }.keyboardShortcut(.defaultAction)
                case .offer: MainButton("パスキーを作る", key: "↩") { model.fill() }.keyboardShortcut(.defaultAction)
                case .stopped(let why) where why.canRetry: MainButton("もう一度試す", key: "↩") { model.look() }.keyboardShortcut(.defaultAction)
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
        case .looking: waiting("探しています")
        case .locked: Text("Gluonはロックされています。").fixedSize(horizontal: false, vertical: true)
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
                                        let more = (model.wanted == nil ? [c.passkey == nil ? "パスワード" : "パスキー"] : []) + (c.username.isEmpty ? [] : [c.username])
                                        if !more.isEmpty { Text(verbatim: more.joined(separator: "　")).help() }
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
                Text(verbatim: "\(site)のパスキーを作り、新しい項目としてGluonに保存します。今ある項目は変えません。").lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if !user.isEmpty { Text(verbatim: "ユーザー名: \(user)").foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle) }
            }
        case .asking: waiting("確認を待っています。出てきた画面で答えてください")
        case .stopped(let why): Text(why.message).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func waiting(_ text: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }.accessibilityElement(children: .combine)
    }
}
