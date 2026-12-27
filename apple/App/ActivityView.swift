import GluonCore
import SwiftUI

/// What programs outside got or were refused. Holds nothing itself: the model forgets it on lock.
struct ActivitySettings: View {
    let model: AppModel
    /// Whether there is anybody to ask.
    var ready = true
    @Environment(\.zoom) private var zoom
    @State private var problem: String?
    @State private var looked = false

    var body: some View {
        Section {
            if !ready {
                empty("今は出せません", "Gluonの常駐が動いていません。次にすることは、Gluonのウインドウに出ています。")
            } else if model.phase != .open {
                empty("ロック中は出しません", "保管庫を開くと、ここに出ます。")
            } else if let problem { Problem("記録を読めませんでした", problem) } else if !model.activity.isEmpty {
                ForEach(Array(model.activity.enumerated()), id: \.offset) { _, u in row(u) }
            } else if looked { empty("まだ使われていません", "ルールでの署名と送信、vlt read、断ったものが、ここに出ます。") } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).accessibilityLabel("読んでいます")
            }
        } header: {
            HStack {
                Text("新しい順")
                Spacer()
                Button("更新") { Task { await look() } }.disabled(model.phase != .open)
            }.styled(.body)
        } footer: {
            Text("直近の200回だけです。Gluonの常駐のメモリにだけあり、ファイルには残しません。ロックすると画面から消え、常駐が止まると全部なくなります。プログラムの名前は本人の名乗りなので、手がかりにとどめてください。").help()
        }
        .task(id: model.phase) { await look() }
    }

    private func look() async {
        (problem, looked) = (nil, false)
        guard model.phase == .open else { return }
        do { try await model.refreshActivity() } catch { if model.phase == .open { problem = AppModel.describe(error) } }
        looked = true
    }
    private func empty(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) { Text(title); Text(detail).help() }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
    private func row(_ u: Use) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(u.time.formatted(.verbatim("\(month: .defaultDigits)/\(day: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian))))
                .monospacedDigit().foregroundStyle(Color.soft).frame(width: 82 * zoom, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: u.caller + (u.target.map { "　" + $0 } ?? "")).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Label(u.result.message, systemImage: u.result.refused ? "xmark" : "checkmark").styled(.callout).foregroundStyle(u.result.refused ? Color.soft : .mark).fixedSize(horizontal: false, vertical: true)
                if !u.parents.isEmpty { Text(verbatim: "呼び出し元: \(u.parents)").help() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
