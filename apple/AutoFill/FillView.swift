import GluonCore
import SwiftUI

struct FillView: View {
    let model: FillModel
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Gluonから\(model.wanted.name)を入力").font(.headline)
            if let note = model.note { Text(note).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 12) { content }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                Text("ダミー専用").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("キャンセル", action: cancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420, height: 300)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .looking:
            ProgressView("探しています")
        case .locked:
            Text("Gluonはロックされています。")
            Button("Touch IDで開いて入力") { model.fill() }.keyboardShortcut(.defaultAction)
        case .choices(let choices):
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(choices, id: \.item) { c in
                        Button { model.fill(c) } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: c.title)
                                if !c.username.isEmpty { Text(verbatim: c.username).font(.caption).foregroundStyle(.secondary) }
                            }
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        case .asking:
            ProgressView("Gluonの確認に答えてください")
        case .stopped(let why):
            Text(why.message)
            if why.canRetry { Button("もう一度試す") { model.look() }.keyboardShortcut(.defaultAction) }
        }
    }
}
