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
                empty(L("Nothing can be shown now"), L("Gluon’s background helper is not running. Gluon’s window shows what to do next."))
            } else if model.phase != .open {
                empty(L("Not shown while Gluon is locked"), L("Open the vault to see it here."))
            } else if let problem { Problem(L("The record could not be read"), problem) } else if !model.activity.isEmpty {
                ForEach(Array(model.activity.enumerated()), id: \.offset) { _, u in row(u) }
            } else if looked { empty(L("Nothing has been used yet"), L("Signatures and requests made with rules, vlt read, and whatever was refused appear here.")) } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).accessibilityLabel(L("Reading"))
            }
        } header: {
            HStack {
                Text(L("Newest first"))
                Spacer()
                Button(L("Refresh")) { Task { await look() } }.disabled(model.phase != .open)
            }.styled(.body)
        } footer: {
            Text(L("Only the last 200 uses. They are kept only in the memory of Gluon’s background helper, never in a file. They disappear from the screen when you lock Gluon, and are all gone when the helper stops. The names of the programs are what they call themselves, so take them only as a hint.")).help()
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
                Text(verbatim: u.caller + (u.target.map { gap + $0 } ?? "")).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Label(u.result.message, systemImage: u.result.refused ? "xmark" : "checkmark").styled(.callout).foregroundStyle(u.result.refused ? Color.soft : .mark).fixedSize(horizontal: false, vertical: true)
                if !u.parents.isEmpty { Text(verbatim: L("Started by: \(u.parents)")).help() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
