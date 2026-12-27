import GluonCore
import SwiftUI

struct FillView: View {
    let model: FillModel
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DummyNotice()
            VStack(alignment: .leading, spacing: 14) {
                Text("Gluonから\(model.wanted.name)を入力").styled(.title, .semibold).accessibilityAddTraits(.isHeader)
                if let note = model.note { Text(note).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 12)
            Rule()
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                SideButton("やめる", key: "esc", action: cancel).keyboardShortcut(.cancelAction)
                switch model.step {
                case .locked: MainButton("Touch IDで開いて入力", "touchid", key: "↩") { model.fill() }.keyboardShortcut(.defaultAction)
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
                    Rule()
                    ForEach(choices, id: \.item) { c in
                        Button { model.fill(c) } label: {
                            VStack(spacing: 0) {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: c.title)
                                        if !c.username.isEmpty { Text(verbatim: c.username).help() }
                                    }
                                    .lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right").foregroundStyle(Color.soft)
                                }
                                .padding(.vertical, 8).contentShape(.rect)
                                Rule()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        case .asking: waiting("確認を待っています。出てきた画面で答えてください")
        case .stopped(let why): Text(why.message).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func waiting(_ text: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(text) }.accessibilityElement(children: .combine)
    }
}
