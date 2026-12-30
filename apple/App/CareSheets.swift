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

    var body: some View { page.quittable(!job.busy) }
    @ViewBuilder private var page: some View {
        if let report = job.report {
            SheetPage(title: L("The backup was made"), width: 520) {
                VStack(spacing: 0) {
                    Hairline()
                    FieldRow(L("Contents")) { Text(L("\(report.items) items. Read back and checked")) }
                    FieldRow(L("File")) { Stored(job.file?.lastPathComponent.visible ?? "") }
                    FieldRow(L("To open it"), last: true) { Text(L("You need the master password you have now. If you made a recovery code, that works too")).fixedSize(horizontal: false, vertical: true) }
                }
                Text(L("In case this Mac breaks, also keep a copy on another disk.")).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
            } buttons: {
                SideButton(L("Show in Finder")) { if let f = job.file { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
                MainButton(L("Close"), key: "↩") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        } else {
            SheetPage(title: L("Make a Backup"), width: 520) {
                Text(L("Makes one file, which stays encrypted.")).foregroundStyle(Color.soft)
                EntryField(L("Current master password"), $job.entry, problem: job.blocked ?? job.problem, submit: choose).disabled(job.busy)
            } buttons: {
                SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(job.busy)
                MainButton(L("Choose Where to Save…"), key: "↩", busy: job.busy, action: choose).disabled(!job.ready || chooser.isOpen)
            }
            .onDisappear { chooser.close() }
        }
    }

    private func choose() {
        guard job.ready, !chooser.isOpen else { return }
        Task {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Gluon-\(fileTime()).gluonbackup"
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

    var body: some View { page.quittable(!job.busy) }
    @ViewBuilder private var page: some View {
        if let report = job.report {
            SheetPage(title: L("\(report.items) items could be read"), width: 520) {
                Text(report.freshness.message).fixedSize(horizontal: false, vertical: true)
                if model.items.contains(where: \.damaged) { Text(L("This does not show whether it contains damaged items.")).help() }
            } buttons: { MainButton(L("Close"), key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        } else {
            SheetPage(title: L("Check a Backup"), width: 520) {
                Text(L("Tries to read every item. Your current vault does not change.")).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true)
                BackupSource(job: job, submit: check)
            } buttons: {
                SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(job.busy)
                MainButton(L("Check"), key: "↩", busy: job.busy, action: check).disabled(!job.ready)
            }
        }
    }
    private func check() { Task { await job.next() } }
}
