import AppKit
import GluonCore
import SwiftUI

/// The two short jobs, which lie over the open vault.
struct BackupSheet: View {
    let model: AppModel
    @State private var job: Job
    @State private var chooser = Chooser()
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, job: Job? = nil) {
        self.model = model
        _job = State(initialValue: job ?? Job(.backup, model))
    }

    var body: some View {
        if let report = job.report {
            SheetPage(title: "バックアップを作りました", width: 520) {
                VStack(spacing: 0) {
                    Hairline()
                    FieldRow("中身") { Text("\(report.items)件。読み返して確かめました") }
                    FieldRow("ファイル") { Stored(job.file?.lastPathComponent.visible ?? "") }
                    FieldRow("開くとき", last: true) { Text("今のマスターパスワードが要ります。復旧コードを作ってあれば、それでも開けます").fixedSize(horizontal: false, vertical: true) }
                }
                Text("Macが壊れたときのために、別のディスクにも置いてください。").foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } buttons: {
                SideButton("Finderで表示") { if let f = job.file { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
                MainButton("閉じる", key: "↩") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        } else {
            SheetPage(title: "バックアップを作る", width: 520, takesSecrets: true) {
                Text("暗号化したまま、1つのファイルにします。").foregroundStyle(Color.soft)
                EntryField("今のマスターパスワード", $job.entry, problem: job.blocked ?? job.problem, submit: choose).disabled(job.busy)
            } buttons: {
                SideButton("やめる", key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(job.busy)
                MainButton("保存先を選ぶ…", key: "↩", busy: job.busy, action: choose).disabled(!job.ready || chooser.isOpen)
            }
            .onDisappear { chooser.close() }
        }
    }

    private func choose() {
        guard job.ready, !chooser.isOpen else { return }
        Task {
            let panel = NSSavePanel()
            let time = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
            panel.nameFieldStringValue = "Gluon-\(time).gluonbackup"
            if let place = await chooser.ask(panel) { await job.backUp(to: place) } // which does nothing after a lock
        }
    }
}

struct VerifySheet: View {
    let model: AppModel
    @State private var job: Job
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, job: Job? = nil) {
        self.model = model
        _job = State(initialValue: job ?? Job(.verify, model))
    }

    var body: some View {
        if let report = job.report {
            SheetPage(title: "\(report.items)件を読めました", width: 520) {
                Text(report.freshness.message).fixedSize(horizontal: false, vertical: true)
                if model.items.contains(where: \.damaged) { Text("壊れた項目が入っているかまでは分かりません。").help() }
            } buttons: { MainButton("閉じる", key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        } else {
            SheetPage(title: "バックアップを確かめる", width: 520, takesSecrets: true) {
                Text("全部の項目を読めるか試します。今の保管庫は変わりません。").foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                BackupSource(job: job, submit: check)
            } buttons: {
                SideButton("やめる", key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(job.busy)
                MainButton("確かめる", key: "↩", busy: job.busy, action: check).disabled(!job.ready)
            }
        }
    }
    private func check() { Task { await job.next() } }
}
