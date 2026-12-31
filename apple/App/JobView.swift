import AppKit
import GluonCore
import SwiftUI
import UniformTypeIdentifiers

/// The long jobs that take the whole window. What may happen when is decided in `Job`; this says it.
struct JobView: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let model: AppModel
    @Bindable var job: Job
    let setup: AgentSetup
    @State private var stopping = false
    @State private var chooser = Chooser()
    @State private var passwordShown = true
    @State private var wanted = ""

    var body: some View {
        page.id(job.page).transition(.opacity)
            .animation(still ? nil : .easeInOut(duration: 0.2), value: job.page)
            .navigationTitle(job.kind == .firstRun ? L("Setting Up Gluon") : "Gluon")
            .sheet(isPresented: $stopping) {
                AskPage(title: job.isMade ? L("Leave the recovery code for later?") : L("Stop here?"), text: job.ifStopped, danger: job.isMade ? L("Later") : L("Stop"), safe: L("Continue")) {
                    if job.isMade { job.later() } else { job.stop() }
                }.guarded()
            }
    }

    @ViewBuilder private var page: some View {
        switch job.page {
        case .allow: allow
        case .file: if job.kind == .importing { export } else { backup }
        case .credential: credential
        case .found: if job.kind == .importing { preview } else if job.kind == .rescue { readable } else { checked }
        case .password: password
        case .save: save
        case .last: last
        case .done: done
        }
    }

    // MARK: What is the same everywhere

    private var name: String {
        switch job.kind {
        case .firstRun: L("First setup")
        case .recovery: L("Make a recovery code")
        case .rotation: L("Replace the keys")
        case .importing: L("Import from another app")
        case .rescue: L("Move to a new vault")
        case .restore: L("Restore from a backup")
        case .startOver: L("Start again")
        case .backup, .verify: "" // sheets
        }
    }
    private var steps: [String] {
        switch job.kind {
        case .firstRun: (job.page == .allow ? [L("Allow the helper")] : []) + [L("Choose a password"), L("Save the recovery code")]
        case .recovery: [L("Current password"), L("Save the recovery code")]
        case .rotation: [job.entry.usesCode ? L("Current recovery code") : L("Current password"), L("New password"), L("Save the recovery code"), L("Replace")]
        case .importing: [L("Choose the file"), L("Choose the items to import"), L("Delete the file")]
        case .rescue: [L("Examine the contents"), L("Check the result"), L("New password"), L("Save the recovery code")]
        case .restore: [L("Choose the file"), L("Check the contents"), L("New password"), L("Save the recovery code")]
        case .startOver: [L("New password"), L("Save the recovery code")]
        case .backup, .verify: []
        }
    }
    private var now: Int {
        switch (job.kind, job.page) {
        case (.importing, .done): 2 // something is still to be done there
        case (.rescue, .done), (.restore, .done): job.counts ? steps.count : 3 // the code may have been put off
        case (_, .done): steps.count
        case (.rotation, .password), (.importing, .found), (.rescue, .found), (.restore, .found), (.recovery, .save), (.firstRun, .save), (.startOver, .save): 1
        case (.rotation, .save), (.rescue, .password), (.restore, .password): 2
        case (_, .last), (_, .save): 3
        default: 0
        }
    }

    private func step(
        _ title: String, _ detail: String = "", stop: String?, @ViewBuilder _ content: () -> some View, @ViewBuilder buttons: () -> some View
    ) -> some View {
        StepWindow(job: name, steps: steps, now: now, title: title, detail: detail, stop: stop, asking: job.asking, content: content, buttons: buttons)
    }
    private func go() { Task { await job.next() } }
    private func quit() { if job.leavesCode { stopping = true } else { job.stop() } }

    /// `types` is for a page with a field: Return belongs to that one, because a key equivalent could run
    /// before the input method. `final` steps have no Return at all.
    private func main(_ title: String, _ symbol: String? = nil, types: Bool = false, final: Bool = false, _ act: (() -> Void)? = nil) -> some View {
        MainButton(title, symbol, key: final ? nil : "↩", busy: job.busy, action: act ?? go)
            // One that is off and has a key would turn grey.
            .keyboardShortcut(types || final || !job.ready ? nil : .defaultAction)
            .disabled(!job.ready)
    }
    private var quitButton: some View { SideButton(L("Cancel"), key: "esc", action: quit).keyboardShortcut(.cancelAction).disabled(job.working) }
    /// Beside the one way back.
    private var quitBeside: some View { TextButton(L("Cancel"), action: quit).keyboardShortcut(.cancelAction).disabled(job.working) }
    private var back: some View { SideButton(L("Back")) { job.back() }.disabled(job.working) }
    @ViewBuilder private var problem: some View { if let p = job.problem { Problem(p) } }

    // MARK: Before

    @ViewBuilder private var allow: some View {
        let misplaced = setup.step == .misplaced
        step(L("Allow Gluon’s background helper"), L("This part keeps the vault after you close the window. It also handles Touch ID and filling in from browsers. You allow it once, in the settings of macOS."), stop: L("Nothing has been made yet. You can go on after you have allowed it.")) {
            if misplaced {
                Problem(L("Please move Gluon"), L("Move Gluon to the “Applications” folder, and then open it again"), color: .warn)
            } else {
                VStack(spacing: 0) {
                    Hairline()
                    FieldRow(L("Where to go")) { Text(L("System Settings → General → Login Items & Extensions")).fixedSize(horizontal: false, vertical: true) }
                    FieldRow(L("Turn on")) { Text(nameInSettings) }
                    FieldRow(L("State now")) {
                        if setup.step == .approval {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L("Waiting for you to allow it. Once it is on, Gluon goes on by itself")).fixedSize(horizontal: false, vertical: true)
                            }
                        } else { Text(L("Not allowed yet")) }
                    }
                }
            }
        } buttons: {
            Spacer()
            if misplaced { main(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) } } else {
                main(L("Open System Settings")) { Task { await setup.allow() } }
            }
        }
    }

    // MARK: Files and passwords of today

    private var export: some View {
        step(L("Choose the file that you exported"), L("Let the other app write its passwords to a file first. Gluon reads .csv files, and .1pux files of 1Password."), stop: L("Nothing will be imported.")) {
            VStack(alignment: .leading, spacing: 18) {
                if let b = job.blocked { Problem(b) }
                Problem(L("This file is not encrypted"), L("Anyone who can open this file can read all of your passwords. Be sure to delete it after the import. The last step shows you how."), color: .warn)
                problem
                Facts([
                    ("Chrome", L("In Google Password Manager, open the settings and download the file under “Export passwords”.")),
                    ("Safari", L("In Apple’s Passwords app, export all passwords to a file from the File menu.")),
                    ("Bitwarden", L("Export your vault and choose .csv, not one of the encrypted formats.")),
                    ("1Password", L("Choose “Export” in the File menu, and then 1PUX. A CSV file leaves out some fields.")),
                ])
            }
        } buttons: {
            quitButton
            Spacer()
            main(L("Choose File…")) {
                Task { if let f = await chooser.file([UTType(filenameExtension: "1pux") ?? .data, .commaSeparatedText]) { await job.readExport(f) } }
            }
            .disabled(chooser.isOpen)
        }
        .onDisappear { chooser.close() }
    }

    private var backup: some View {
        step(L("Check a Backup"), L("First, Gluon only checks whether it can be read."), stop: sentences(L("Nothing changes."), job.hadVault ? L("Your current vault stays as it is too.") : "")) {
            BackupSource(job: job, submit: go)
        } buttons: { quitButton; Spacer(); main(L("Check"), types: true) }
    }

    @ViewBuilder private var credential: some View {
        let field = EntryField(L("Current master password"), $job.entry, problem: job.blocked ?? job.problem, submit: go).disabled(job.busy)
        if job.kind == .rotation {
            step(L("Replace password and keys"), L("For when you forgot your password, or when somebody may have seen your password or recovery code. Nothing changes until you press “Replace” at the end."), stop: L("Nothing changes.")) {
                VStack(alignment: .leading, spacing: 18) {
                    if job.repeats { Problem(L("The last change of keys stopped halfway"), L("It starts again from the beginning. Throw away the new recovery code from that time."), color: .warn) }
                    field
                    Facts([
                        (L("Becomes new"), L("The master password, the recovery code and the keys that protect the contents")), (L("Stays the same"), L("The items you saved. The passwords of your sites stay the same too.")),
                        (L("Remaining danger"), L("Earlier backups still open with the old password. You will be shown what to do about them at the end.")),
                    ])
                }
            } buttons: { quitButton; Spacer(); main(L("Next"), types: true) }
        } else {
            step(L("Make a recovery code"), L("This code opens the vault if you forget your master password. First, enter your current password."), stop: L("Nothing changes.")) { field } buttons: { quitButton; Spacer(); main(L("Next"), types: true) }
        }
    }

    // MARK: What was found

    private func number(_ text: String) -> some View { Text(text).styled(.number, .medium) }
    private func noted(_ text: String, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 3) { Text(text).fixedSize(horizontal: false, vertical: true); Text(help).help() }
    }

    private var readable: some View {
        step(L("\(job.found?.items ?? 0) items can be moved"), L("Only the items that could be read go into a vault with new keys."), stop: L("Nothing changes. The old vault stays as it is.")) {
            VStack(spacing: 0) {
                Hairline()
                FieldRow(L("To move")) { number(L("\(job.found?.items ?? 0) items")) }
                if let lost = job.found?.lost, lost > 0 {
                    FieldRow(L("Cannot be moved")) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            number(L("\(lost) items")).fixedSize()
                            Label(L("Damaged, so it cannot be read. It stays in the old file"), systemImage: "exclamationmark.triangle").styled(.callout).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                // It starts again after a restore. None at all says nothing about the age, and would only frighten.
                if let n = job.found?.changes, n > 0 {
                    FieldRow(L("Number of changes")) {
                        VStack(alignment: .leading, spacing: 3) { number(L("\(n) times")); Text(L("How many times something was saved so far. If this is fewer than you expect, the vault may be an old one.")).help() }
                    }
                }
                FieldRow(L("Latest state")) { noted(L("Cannot be checked"), L("If you changed your password but this opened with the old one, it is an old vault.")) }
                rulesGo
                FieldRow(L("Recovery code"), last: true) { Text(L("The old one does not work with the new vault. You can make a new one after the move.")).fixedSize(horizontal: false, vertical: true) }
            }
        } buttons: { quitButton; Spacer(); main(L("Choose a New Password")) }
    }

    private var rulesGo: some View {
        FieldRow(L("Rules")) { Text(L("All automatic rules are removed. Later, allow again the ones that you want to go on using.")).fixedSize(horizontal: false, vertical: true) }
    }

    private var checked: some View {
        step(L("\(job.report?.items ?? 0) items could be read"), stop: sentences(L("Nothing changes."), job.hadVault ? L("Your current vault stays as it is too.") : "")) {
            VStack(spacing: 0) {
                Hairline()
                FieldRow(L("File")) { Stored(job.file?.lastPathComponent.visible ?? "") }
                FieldRow(L("Latest state")) { Text(L("Not known")) }
                rulesGo
                FieldRow(L("Not included"), last: !job.hadVault) { Text(L("Items added and changes made after this backup")).fixedSize(horizontal: false, vertical: true) }
                if job.hadVault { FieldRow(L("Your current vault"), last: true) { Text(L("After restoring, the app can no longer open it. The file is not deleted.")).fixedSize(horizontal: false, vertical: true) } }
            }
        } buttons: { quitButton; Spacer(); main(L("Choose a New Password")) }
    }

    private var preview: some View {
        let p = job.preview, left = p?.left ?? []
        let kept = left.filter(\.isKept), lost = left.filter { !$0.isKept }
        let none = p?.items.isEmpty != false
        let missing = left.filter(\.isWhole).reduce(0) { $0 + $1.count }, told = (p?.rows ?? []).map(String.init).joined(separator: ", ")
        let rows: String? = told.isEmpty ? nil : missing > p?.rows.count ?? 0 ? L("Rows in the file: \(told) and more") : L("Rows in the file: \(told)")
        return step(none ? L("There are no items to import") : L("Choose the items to import"), none ? L("Nothing changes in the other app.") : L("Only what you choose is imported. Nothing changes in the other app, or in the items that you already have. If you choose something that is already in Gluon, you will have it twice."), stop: sentences(job.hasTried ? L("They may already be there. If you stop, lock the vault, open it again, and look at your items.") : L("Nothing will be imported."), L("The exported file is still there, so please delete it."))) {
            VStack(alignment: .leading, spacing: 14) {
                if let p, !none {
                    Problem(L("Please do not import everything"), L("Gluon has not been checked by an expert yet. Choose only what you could replace if it leaked, and keep it in the other app too."), color: .warn)
                    ImportList(items: p.items, chosen: Binding { job.chosen } set: { job.pick($0) }, wanted: $wanted).disabled(job.working || job.hasTried)
                }
                if job.hasTried { Text(L("It is not known whether the items were imported, so you cannot choose others. Pressing the button again does not import anything twice.")).help() }
                VStack(spacing: 0) {
                    Hairline()
                    if !kept.isEmpty {
                        FieldRow(L("Changes its form")) {
                            VStack(alignment: .leading, spacing: 5) { counts(kept); Text(L("Gluon cannot use this form, so it is kept as text in an extra field")).help() }
                        }
                    }
                    FieldRow(L("Cannot be imported"), last: true) { if lost.isEmpty { Text(L("None")) } else { VStack(alignment: .leading, spacing: 5) { counts(lost); if let rows { Text(rows).help() } } } }
                }
                problem
            }
        } buttons: { quitButton; Spacer(); main(job.chosen.isEmpty ? L("Import the Chosen Items") : L("Import \(job.chosen.count) Items"), final: true) } // Return belongs to the search
    }
    private func counts(_ all: [ImportPreview.Left]) -> some View {
        ForEach(Array(all.enumerated()), id: \.offset) { _, l in
            HStack { Text(l.name); Spacer(); Text(L("\(l.count) items")).monospacedDigit() }.accessibilityElement(children: .combine)
        }
    }

    // MARK: The new password

    private var password: some View {
        // Where a vault gives way to another one, the last button has no Return.
        let final = job.kind == .startOver || job.kind == .rescue || job.kind == .restore && job.hadVault
        let title = job.kind == .firstRun ? L("Choose a master password") : job.kind == .startOver ? L("Start again with an empty vault") : L("Choose a new master password")
        return step(title, L("This password opens Gluon. You will use it every day, so choose one that you can remember. Neither Gluon nor its makers can tell you a forgotten password."), stop: stopAtPassword) {
            VStack(alignment: .leading, spacing: 14) {
                if job.kind == .startOver {
                    Facts([(L("What you lose"), L("None of your current items are in the new vault.")), (L("What stays"), L("The file of your current vault, and the password and the recovery code that open it. Keep all of them."))])
                }
                SecretField(prompt: job.kind == .firstRun ? L("Master password") : L("New master password"), text: $job.password, mono: true, shown: $passwordShown, first: true) { if !final { go() } }.disabled(job.working)
                if job.leavesCode { Text(L("The new recovery code that you just kept works after the change. Do not throw it away yet.")).help() }
                StrengthLine(strength: job.strength, same: job.isSameAsNow, text: job.password)
                HStack(spacing: 18) {
                    TextButton(L("Suggest Six Words")) {
                        passwordShown = true // nobody can keep what was never seen
                        Task { await job.suggest() }
                    }
                    if job.kind == .firstRun { TextButton(L("Restore from a Backup…")) { model.begin(.restore) } }
                }.disabled(job.working)
                problem
            }
        } buttons: {
            if job.kind != .firstRun { quitButton }
            Spacer()
            main(whatPasswordDoes, types: true, final: final)
        }
    }
    private var whatPasswordDoes: String {
        switch job.kind {
        case .firstRun: L("Make the Vault")
        case .startOver: L("Make an Empty Vault")
        case .rescue: L("Move \(job.found?.items ?? 0) Items")
        case .restore: L("Restore \(job.report?.items ?? 0) Items")
        default: L("Next")
        }
    }
    private var stopAtPassword: String? {
        switch job.kind {
        case .firstRun: nil
        case .rotation: L("Nothing has changed yet. Your current password and recovery code still work.")
        default: sentences(L("Nothing changes."), job.hadVault ? L("The file of your current vault is not deleted when you make a new vault.") : "")
        }
    }

    // MARK: The new recovery code

    private var save: some View {
        let made = job.kind == .firstRun || job.kind == .startOver
        return step(
            made ? L("The vault is ready. Next is the recovery code") : L("Save a recovery code"),
            L("This is the only way to open the vault if you forget your master password. You do not need it in daily use."),
            stop: job.kind == .rotation ? L("Nothing has changed yet. Your current password and recovery code still work.")
                : job.kind == .recovery ? L("Nothing changes. If you have an earlier recovery code, it still works.")
                : L("You can already use the vault. You can make the recovery code later, but if you forget your password before that, you lose all of your items.")
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if let code = job.shown {
                    PaperGrid(parts: RecoveryPage.groups(of: code), columns: 4, lead: ("VLT1", L("Write this too")))
                    Text(L("Write from left to right, in the order of the numbers. Gluon cannot tell whether you wrote it correctly. Please compare each character.")).help()
                } else {
                    Problem(L("Anyone who has both this code and the vault can open everything"), L("After saving it, print it or move it to a USB drive, and delete it from this Mac. A place that you can lock is best."), color: .warn)
                    if job.kept == .printed { Text(L("Look at the printed page and check that the whole code is on it. If it is, register it with the button below.")).fixedSize(horizontal: false, vertical: true) }
                    if job.kind == .rotation { Text(L("Do not throw away your current recovery code yet.")).help() }
                }
                HStack(spacing: 18) {
                    if job.shown != nil || job.kept == .printed { TextButton(L("Save to a File…"), action: saveFile) }
                    TextButton(job.kept == .printed ? L("Print Again…") : L("Print…")) { Task { await job.print(RecoveryPage.print) } }
                    if job.shown == nil { TextButton(L("Copy It from the Screen by Hand")) { Task { await job.show() } } } else { TextButton(L("Hide Code")) { job.hide() } }
                }.disabled(job.working || chooser.isOpen)
                problem
            }
        } buttons: {
            if job.isMade { SideButton(L("Later")) { if job.leavesCode { stopping = true } else { job.later() } }.disabled(job.working) } else if job.kind == .rotation { back; quitBeside } else { quitButton }
            Spacer()
            if job.shown != nil || job.kept == .printed {
                main(job.kind == .rotation ? L("It Is on Paper, Go On") : L("It Is on Paper, Register It"), final: true) { Task { await job.isOnPaper() } }
            } else {
                main(L("Save Recovery Code…")) { saveFile() }.disabled(chooser.isOpen)
            }
        }
        .onDisappear { chooser.close() }
    }
    private func saveFile() {
        guard job.ready, !chooser.isOpen else { return }
        Task {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = L("Gluon Recovery Code-\(fileTime()).pdf")
            panel.allowedContentTypes = [.pdf]
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            panel.message = L("The file can be read only by you. Delete it from this Mac later.")
            // Which does nothing after a lock.
            if let place = await chooser.ask(panel) { await job.save(to: place, draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) }) }
        }
    }

    // MARK: The end

    private var last: some View {
        step(
            L("Ready to replace"), L("This takes a little time. The vault is locked at the end, so open it with your new password."),
            stop: job.committing ? nil : L("Nothing has changed yet. Your current password and recovery code still work.")
        ) {
            VStack(alignment: .leading, spacing: 18) {
                Facts([
                    (L("Stops working"), L("Your current master password and recovery code")), ("Touch ID", L("Cannot be used until you open the vault with your new password")),
                    (L("Earlier recovery code"), L("Do not throw it away until you have opened the vault with your new password, made a new backup, and checked that this backup opens with the new password")),
                ])
                if job.committing {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L("Replacing the keys. Do not close your Mac")).fontWeight(.medium) }
                        .onAppear { announce(L("Replacing the keys. Do not close your Mac")) }
                }
                problem
            }
        } buttons: { back; quitBeside; Spacer(); main(L("Replace"), final: true) }
    }

    private var newCode: String {
        guard let kept = job.kept else { return "" }
        return kept == .file ? L("Print the file you saved, or move it to a USB drive. Once that is done, delete the file from this Mac.") : L("Keep the paper in a place that you can lock.")
    }
    @ViewBuilder private var showFile: some View {
        if let f = model.savedCode { SideButton(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
    }

    @ViewBuilder private var done: some View {
        switch job.kind {
        case .recovery:
            step(L("The recovery code is registered"), stop: nil) {
                Facts([
                    (L("What to do next"), newCode), (L("Earlier code"), L("If you had an earlier code, it no longer opens your current vault. Backups made earlier, automatic ones too, still open with the earlier code.")),
                    (L("If it was seen"), L("If somebody may have seen the earlier code, this is not enough. Use “Replace password and keys”.")),
                ])
            } buttons: { Spacer(); showFile; main(L("Close")) { job.stop() } }
        case .importing:
            step(L("\(job.chosen.count) items were imported"), L("Last, delete the exported file."), stop: L("The file that is not encrypted is still there.")) {
                Facts([
                    (L("How to delete it"), L("Move it to the Trash in Finder. Then right-click this file in the Trash and choose “Delete Immediately…”.")), (L("File"), job.file?.lastPathComponent.visible ?? ""),
                    (L("Other copies"), L("Also check iCloud Drive, Time Machine, and anywhere you sent it. Gluon cannot see those.")),
                ])
            } buttons: {
                TextButton(L("I Deleted It, Close")) { job.stop() }
                Spacer()
                main(L("Show in Finder")) { if let f = job.file { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
            }
        default:
            let n = job.kind == .rescue ? job.found?.items ?? 0 : job.report?.items ?? 0
            step(job.kind == .rescue ? L("\(n) items were moved") : L("\(n) items were restored"), L("From now on, open the vault with your new password."), stop: nil) {
                Facts([
                    (L("Recovery code"), !job.counts ? L("The new vault does not have one yet. Make one before you forget your password.") : sentences(L("The new one is registered."), newCode)),
                    (L("Rules"), L("All automatic rules were removed. If you want to go on using one for Git signatures or vlt http, allow it again on the page of its item.")),
                    (L("The earlier one"), sentences(job.hadVault ? L("Only the earlier password and the earlier recovery code open the file of the old vault.") : L("Only the earlier password and the earlier recovery code open the file of the backup."), L("Do not throw them away until you are sure that nothing is missing in the new vault."))),
                ])
            } buttons: { Spacer(); showFile; main(L("Close")) { job.stop() } }
        }
    }
}

/// What the owner can take from an export. None is chosen at first, and there is no button for all of them.
private struct ImportList: View {
    @Environment(\.zoom) private var zoom
    let items: [ImportPreview.Named]
    @Binding var chosen: Set<Int>
    @Binding var wanted: String

    private var shown: [Int] {
        guard !wanted.isBlank else { return Array(items.indices) }
        return items.indices.filter { i in
            [items[i].title, items[i].username, items[i].site].contains { $0.localizedStandardContains(wanted) }
        }
    }
    var body: some View {
        let shown = shown
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField(L("Search by name, user name or site"), text: $wanted).textFieldStyle(.roundedBorder).controlSize(.large).styled(.body).exact()
                Text(L("\(chosen.count) of \(items.count) chosen")).styled(.callout).monospacedDigit().foregroundStyle(Color.soft).fixedSize()
            }.padding(.bottom, 10)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown, id: \.self) { row($0) }
                    if shown.isEmpty { Text(L("Not found")).help().padding(14) }
                }
            }
            .frame(height: min(CGFloat(max(shown.count, 1)) * 44 + 2, 224) * zoom)
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.rule) }
        }
    }
    private func row(_ i: Int) -> some View {
        let item = items[i]
        let under = [item.username, item.site].filter { !$0.isBlank }.map(\.visible).joined(separator: gap)
        let twin: String? = switch item.twin { case .alone: nil; case .here: L("Already in Gluon"); case .earlier: L("Also higher up in the file") }
        return Toggle(isOn: Binding { chosen.contains(i) } set: { if $0 { chosen.insert(i) } else { chosen.remove(i) } }) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: item.title.isBlank ? L("No Name") : item.title.visible).lineLimit(1)
                    if !under.isEmpty { Text(verbatim: under).styled(.small).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 0)
                if let twin { Text(twin).styled(.small).foregroundStyle(Color.soft).fixedSize() }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .toggleStyle(.checkbox).padding(.horizontal, 12).frame(height: 44 * zoom)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

/// How good the password is, before it is used. Four steps, and in words.
private struct StrengthLine: View {
    let strength: Strength?
    let same: Bool
    let text: String

    private var said: (String, Bool) {
        guard let strength, !text.isEmpty else { return (L("At least 12 characters that are hard to guess. A few words that have nothing to do with each other are easier to remember."), true) }
        if same { return (L("The same as now. Please choose a different one"), false) }
        guard strength.isEnough else { return (text.count < 12 ? L("Too short. Please use at least 12 characters") : L("Easy to guess. Please add words that have nothing to do with the others"), false) }
        return (strength.score > 3 ? L("Very strong") : L("Good enough"), true)
    }
    /// What cannot be seen, or would not be typed the same way tomorrow.
    private var remark: String? {
        if text.needsEye { return L("It contains characters such as Japanese ones. On the lock screen you can only type them after you show them with the eye button.") }
        if text.contains(where: { !$0.isASCII }) { return L("It contains characters like ä or é. They can be hard to type on another keyboard.") }
        return text != text.trimmingCharacters(in: .whitespaces) ? L("There is a space at the beginning or at the end") : nil
    }
    var body: some View {
        let (words, good) = said
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(1..<5, id: \.self) { i in
                    Capsule().fill(i <= (text.isEmpty ? 0 : strength?.score ?? 0) ? (good ? Color.mark : .bad) : Color.rule).frame(height: 4)
                }
            }.frame(maxWidth: 240).accessibilityHidden(true)
            if text.isEmpty || strength == nil { Text(words).help() } else {
                Label(words, systemImage: good ? "checkmark" : "xmark.circle").styled(.callout).foregroundStyle(good ? Color.mark : .bad).fixedSize(horizontal: false, vertical: true)
            }
            if let remark { Text(remark).help() }
        }
    }
}

/// A backup, and what opened the vault when it was made.
struct BackupSource: View {
    @Bindable var job: Job
    let submit: () -> Void
    @State private var chooser = Chooser()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let f = job.file { Stored(f.lastPathComponent.visible) } else { Text(L("Please choose a file")).foregroundStyle(Color.soft) }
                Spacer()
                Group {
                    if job.file == nil { MainButton(L("Choose File…"), action: choose) } else { SideButton(L("Choose…"), action: choose) }
                }
                .disabled(chooser.isOpen)
            }
            if job.file == nil, !job.entry.text.isEmpty { // or nothing says why the button at the bottom cannot be pressed
                Text(L("First choose the file of the backup. Then you can press “Check”.")).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            }
            EntryField(L("The password from when the backup was made"), $job.entry, problem: job.problem, submit: submit)
        }
        .disabled(job.busy)
        .onDisappear { chooser.close() }
    }
    private func choose() { Task { if let f = await chooser.file(startingIn: job.backupFolder) { job.choose(f) } } }
}

/// One panel of macOS at a time. It does not block the window, so that the automatic lock goes on, and must
/// go away with the page that asked.
@MainActor @Observable final class Chooser {
    private var panel: NSSavePanel?
    var isOpen: Bool { panel != nil }

    func ask(_ new: NSSavePanel) async -> URL? {
        guard panel == nil else { return nil }
        panel = new
        defer { panel = nil }
        return await new.begin() == .OK ? new.url : nil
    }
    func file(_ types: [UTType] = [], startingIn folder: URL? = nil) async -> URL? {
        let new = NSOpenPanel()
        new.directoryURL = folder // macOS ignores one that is not there
        new.allowedContentTypes = types
        return await ask(new)
    }
    func close() { panel?.cancel(nil) }
}
