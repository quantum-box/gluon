import AppKit
import GluonCore
import SwiftUI

private var restoreCost: String { L("What you lose: changes made after the backup") }
private struct OtherWays<Ways: View>: View {
    @ViewBuilder var ways: Ways
    var body: some View {
        Text(L("Other ways")).fontWeight(.semibold).padding(.top, 24).padding(.bottom, 6)
        Hairline()
        ways
    }
}
private struct StartOverWay: View {
    let model: AppModel
    var body: some View { Way(L("Start Again with an Empty Vault…"), L("What you lose: all of your current items. The file is kept, not deleted")) { model.begin(.startOver) } }
}

/// The vault was stopped before it was opened. Must be replaced on every lock, because it holds what the
/// owner typed.
struct StoppedPage: View {
    let model: AppModel
    @State private var job: Job
    @State private var vaults: [Rescuable]?
    @State private var chosen: Data?
    @State private var problem: String?

    init(model: AppModel) {
        self.model = model
        _job = State(initialValue: Job(.rescue, model))
    }

    private var why: String {
        switch model.refused {
        case .rollbackRejected: L("The vault has gone back to an older state than the one seen before. An old copy may have taken its place, or somebody may have exchanged it.")
        case .anchorMissing: L("The record that shows whether this is the latest state is missing. This also happens after moving to a new Mac.")
        case .integrityFailure: L("The contents of the vault were altered, or they are damaged.")
        default: L("Something in the file or in the record of the latest state is different from before.")
        }
    }

    var body: some View {
        switch model.refused {
        case .trialFormat: trial
        case .unsupportedFormat: newer
        default: stopped
        }
    }

    /// From before the format was fixed, so there is nothing in it to be saved.
    private var trial: some View {
        TroublePage(symbol: "testtube.2", title: L("This vault is from a prototype"), facts: [
            (L("What happened"), L("This vault was made with a prototype, before the way of saving was decided. It was only meant for dummy data, so this version of Gluon cannot open it. It is not damaged.")),
            (L("State now"), L("Gluon has not changed anything.")),
            (L("What to do next"), L("Start again with an empty vault. The old file is kept, not deleted. The new vault will also open with later versions.")),
        ]) {
            HStack(spacing: 10) {
                MainButton(L("Start Again…"), key: "↩") { model.begin(.startOver) }.keyboardShortcut(.defaultAction)
                SideButton(L("Check Again")) { Task { await model.start() } }
            }.padding(.top, 20)
        }
    }

    /// Nothing is wrong with it. Whatever this program did now could lose what it does not know.
    private var newer: some View {
        TroublePage(symbol: "arrow.up.circle", title: L("You need a newer version of Gluon"), facts: [
            (L("What happened"), L("This vault contains something made with a newer version of Gluon. It is not damaged.")),
            (L("State now"), L("Gluon has not changed anything.")),
            (L("What to do next"), L("Update Gluon, and then open the vault again.")),
        ]) {
            MainButton(L("Check Again"), key: "↩") { Task { await model.start() } }.keyboardShortcut(.defaultAction).padding(.top, 20)
            OtherWays {
                Way(L("Restore from a Backup…"), restoreCost) { model.begin(.restore) }
                StartOverWay(model: model)
            }
        }
    }

    private var stopped: some View {
        Group {
            if let vaults, vaults.isEmpty { missing } else {
                TroublePage(symbol: "hand.raised", title: L("Gluon stopped before opening the vault"), facts: [
                    (L("What happened"), why), (L("State now"), L("Gluon has not changed anything.")),
                    (L("What to do next"), L("Enter your password to find out how many items can be read. This only looks, and changes nothing.")),
                ]) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let vaults, vaults.count > 1 {
                            Picker(L("Vault to examine"), selection: $chosen) {
                                ForEach(vaults) { v in Text(v.inUse ? L("The one in use, \(Self.day(v.changed))") : L("Another vault, \(Self.day(v.changed))")).tag(Data?.some(v.id)) }
                            }.pickerStyle(.radioGroup).labelsHidden()
                            Text(L("These are the dates of the files. They are a hint for telling them apart, not a proof.")).help()
                        }
                        if let problem { Problem(L("It could not be examined"), problem) }
                        EntryField(L("Master password you have used so far"), $job.entry, problem: job.problem, submit: examine) {
                            MainButton(L("Examine the contents"), key: "↩", busy: job.busy, action: examine).disabled(!job.ready || chosen == nil).fixedSize()
                        }
                    }
                    .disabled(job.busy).padding(.top, 20)
                    OtherWays {
                        Way(L("Check Again"), L("You lose nothing. For example, after you put the file back")) { Task { await model.start() } }
                        Way(L("Restore from a Backup…"), restoreCost) { model.begin(.restore) }
                        StartOverWay(model: model)
                    }
                    .disabled(job.busy)
                }
            }
        }
        .task {
            do { vaults = try await model.rescuable() } catch { problem = AppModel.describe(error) }
            chosen = vaults?.first?.id
        }
    }

    private var missing: some View {
        TroublePage(symbol: "questionmark.folder", title: L("The file of the vault was not found"), facts: [
            (L("What happened"), L("It may have been deleted or moved somewhere else.")), (L("State now"), L("Gluon has not changed anything.")),
            (L("What to do next"), L("If you have a backup, restore from it. If you can put the file back, do that and then press “Check Again”.")),
        ]) {
            HStack(spacing: 10) {
                MainButton(L("Restore from a Backup…"), key: "↩") { model.begin(.restore) }.keyboardShortcut(.defaultAction)
                SideButton(L("Check Again")) { Task { await model.start() } }
            }.padding(.top, 20)
            OtherWays { StartOverWay(model: model) }
        }
    }

    private func examine() {
        guard let v = vaults?.first(where: { $0.id == chosen }) else { return }
        Task { await job.examine(v) }
    }
    /// 2026/12/30, or Dec 30, 2026.
    static func day(_ d: Date) -> String {
        Texts.now.language == "ja" ? numbers(d) : d.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Texts.now.locale, calendar: .init(identifier: .gregorian)))
    }
    private static func numbers(_ d: Date) -> String {
        d.formatted(.verbatim("\(year: .defaultDigits)/\(month: .twoDigits)/\(day: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
    }
}

/// Nothing is wrong with the vault as far as anyone knows. Only the password is missing.
struct CannotOpenPage: View {
    let model: AppModel
    let useCode: () -> Void
    let back: () -> Void
    var body: some View {
        TroublePage(symbol: "questionmark.circle", title: L("If you cannot open it"), facts: [
            (L("State now"), L("The vault stays on this Mac. If you find your password or recovery code later, you can still open it.")), (L("What to do next"), L("If you have the file or the paper with your recovery code, you can open the vault with it. After that, you choose a new password.")),
            (L("Good to know"), L("Without the password and the recovery code, there is no way to get the contents out.")),
        ]) {
            HStack(spacing: 10) {
                MainButton(L("Open with Recovery Code"), key: "↩", action: useCode).keyboardShortcut(.defaultAction)
                SideButton(L("Back"), key: "esc", action: back).keyboardShortcut(.cancelAction)
            }.padding(.top, 20)
            OtherWays {
                Way(L("Restore from a Backup…"), sentences(L("You need the password or the recovery code from when it was made."), restoreCost)) { model.begin(.restore) }
                StartOverWay(model: model)
            }
        }
    }
}

/// The way to the vault does not work. Never offers to replace a vault that may be fine.
struct UnreachablePage: View {
    let why: Failure
    let setup: AgentSetup
    let retry: () -> Void
    /// Replaces a background part that does not answer as it should.
    let again: () -> Void

    var body: some View {
        switch why {
        case .unreachable, .outdated, .impostor:
            TroublePage(symbol: "exclamationmark.triangle", title: L("Gluon’s background helper cannot be reached"), facts: why == .impostor ? [
                (L("What happened"), L("Another program claims to be Gluon.")), (L("State now"), L("No secret was sent to it.")),
                (L("What to do next"), L("If you have just updated Gluon, “Reconnect” may solve this. If you know no reason for it, quit Gluon without entering your password.")),
            ] : [
                (L("What happened"), why == .outdated ? L("Gluon’s background helper is another version than this window.") : L("The part that keeps the vault does not answer.")), (L("State now"), L("From here it is not known whether the vault is open.")),
                (L("What to do next"), L("Gluon connects again. If this keeps happening, restart your Mac. A restart always closes the vault.")),
            ]) {
                HStack(spacing: 10) {
                    // Not one press away if somebody else may be answering.
                    MainButton(L("Reconnect"), key: why == .impostor ? nil : "↩", action: again).keyboardShortcut(why == .impostor ? nil : .defaultAction)
                    SideButton(L("Open Login Items")) { setup.openSettings() }
                }.padding(.top, 20)
            }
        case .unsigned:
            TroublePage(symbol: "signature", title: L("This Gluon cannot open the vault"), facts: [
                (L("What happened"), L("This Gluon is not signed. The window and the background helper cannot check each other.")), (L("State now"), L("The vault has not been touched.")), (L("What to do next"), L("Please use a signed version of Gluon.")),
            ]) { EmptyView() }
        default:
            TroublePage(symbol: "externaldrive.badge.exclamationmark", title: L("The vault cannot be read now"), facts: [
                (L("What happened"), why == .storage ? L("The disk cannot be read or written.") : why == .busy ? L("Something else is using the vault.") : why.message),
                (L("State now"), L("The vault is not gone.")),
                (L("What to do next"), why == .storage ? L("Check that the disk has free space, and then try again.") : L("Wait a moment, and then try again.")),
            ]) { MainButton(L("Check Again"), key: "↩", action: retry).keyboardShortcut(.defaultAction).padding(.top, 20) }
        }
    }
}

/// macOS does not let the background part run, although it did before.
struct NotAllowedPage: View {
    let setup: AgentSetup
    var body: some View {
        switch setup.step {
        case .misplaced:
            TroublePage(symbol: "folder", title: L("Please move Gluon"), facts: [
                (L("What happened"), L("Gluon is outside the “Applications” folder.")), (L("State now"), L("The vault has not been touched.")),
                (L("What to do next"), L("Move Gluon to the “Applications” folder, and then open it again")),
            ]) { MainButton(L("Show in Finder"), key: "↩") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }.keyboardShortcut(.defaultAction).padding(.top, 20) }
        case .refusedByMac(let why):
            TroublePage(symbol: "switch.2", title: L("Gluon’s background helper could not be registered"), facts: [
                (L("What happened"), why), (L("State now"), L("The contents of the vault are not lost.")),
                (L("What to do next"), L("Try again. If this keeps happening, turn \(nameInSettings) off and on again under “Login Items & Extensions” in System Settings. If that does not help, log out of your Mac.")),
            ]) {
                HStack(spacing: 10) {
                    MainButton(L("Try Again"), key: "↩") { Task { await setup.registerAgain() } }.keyboardShortcut(.defaultAction)
                    SideButton(L("Open System Settings")) { setup.openSettings() }
                }.padding(.top, 20)
            }
        default:
            TroublePage(symbol: "switch.2", title: L("The background helper is not allowed to run"), facts: [
                (L("What happened"), L("Gluon’s background helper is turned off in the settings of macOS.")), (L("State now"), L("The vault cannot be opened until you turn it on.")),
                (L("What to do next"), L("Turn on \(nameInSettings) in System Settings → General → Login Items & Extensions. Once it is on, Gluon comes back by itself.")),
            ]) {
                HStack(spacing: 10) {
                    MainButton(L("Open System Settings"), key: "↩") { Task { await setup.allow() } }.keyboardShortcut(.defaultAction)
                    SideButton(L("Check Again")) { Task { await setup.look() } }
                }.padding(.top, 20)
            }
        }
    }
}
