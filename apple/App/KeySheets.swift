import AppKit
import GluonCore
import SwiftUI

/// Makes a Secret Key, and keeps it in a file.
struct MakeSecretKeySheet: View {
    let model: AppModel
    @State private var password = ""
    @State private var problem: Trouble?
    @State private var busy = false
    @State private var chooser = Chooser()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: L("Make a Secret Key"), width: 480) {
            Text(L("Gluon saves it as a PDF. Print it, and keep it apart from your devices.")).fixedSize(horizontal: false, vertical: true)
            Text(L("Anyone who has both the Secret Key and your master password can read everything, from anywhere. An earlier Secret Key stops working.")).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            SecretField(prompt: L("Current master password"), text: $password, first: true, submit: choose).disabled(busy)
            if let problem { Problem(problem) }
            Text(L("New devices need this password too. If you change it later, make a new Secret Key.")).help()
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            MainButton(L("Choose Where to Save…"), key: "↩", busy: busy, action: choose).disabled(password.isEmpty || busy || chooser.isOpen)
        }
        .quittable(!busy)
        .onDisappear { chooser.close() }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func choose() {
        guard !password.isEmpty, !busy, !chooser.isOpen else { return }
        Task {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Gluon-Secret-Key-\(fileTime()).pdf"
            panel.allowedContentTypes = [.pdf]
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            panel.message = L("The file can be read only by you. Delete it from this Mac later.")
            guard let place = await chooser.ask(panel) else { return }
            (busy, problem) = (true, nil)
            defer { busy = false }
            do {
                try await model.makeKey(password: password, at: place, draw: { KeyPage.make($0) }, read: { KeyPage.code(in: $0) })
                NSWorkspace.shared.activateFileViewerSelecting([place])
                dismiss()
            } catch AppModel.KeyTrouble.shared {
                problem = Trouble(L("This place is sent to iCloud"), L("Other copies would remain. Choose a place that is only on this Mac, such as Downloads, or a USB drive."))
            } catch {
                if error as? Failure == .unlockFailed { password = "" }
                problem = Trouble(L("The Secret Key was not made"), error as? Failure == .unlockFailed ? L("The password is wrong.") : sentences((error as? Failure ?? .unreachable).message))
            }
        }
    }
}

/// The Secret Key once more, for a new device.
struct KeySheet: View {
    let model: AppModel
    let code: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: L("Secret Key"), width: 460) {
            Text(L("On the new device, choose to start with the Secret Key. Scan this QR code or type the key, and then enter your master password.")).fixedSize(horizontal: false, vertical: true)
            if let picture = PairSheet.picture(code) {
                Image(nsImage: picture).interpolation(.none).resizable().frame(width: 200, height: 200).padding(12).background(.white, in: .rect(cornerRadius: 8))
                    .frame(maxWidth: .infinity).accessibilityLabel(L("QR code to scan with the other device"))
            }
            Text(verbatim: code).styled(.body, mono: true).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Text(L("Do not show it to anyone else.")).help()
        } buttons: { MainButton(L("Close"), key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }
}

/// Joins the owner's other devices without any of them.
struct EnterKeySheet: View {
    let model: AppModel
    @State private var code = ""
    @State private var password = ""
    @State private var unread = false
    @State private var chooser = Chooser()
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel) {
        self.model = model
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: L("Start with the Secret Key"), width: 480) {
            TextField(L("Secret Key (GSK0-…)"), text: $code, axis: .vertical).lineLimit(1...3).textFieldStyle(.roundedBorder).styled(.body, mono: true).exact().disabled(asking.waiting)
                .accessibilityLabel(L("Secret Key"))
                .onChange(of: code) { if code.contains(where: \.isNewline) { code.removeAll(where: \.isNewline) } }
            TextButton(L("Read from a File…"), action: read).disabled(chooser.isOpen || asking.waiting)
            if unread { Problem(L("No Secret Key was found"), L("Choose the PDF that you saved with Gluon, or type the key above.")) }
            SecretField(prompt: L("Master password of your other devices"), text: $password, submit: go).disabled(asking.waiting)
            Text(L("The items of your devices are brought together with those on this Mac. Nothing is deleted. The password of this Mac stays as it is.")).help()
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction)
            MainButton(L("Continue"), key: "↩", busy: asking.waiting, action: go).keyboardShortcut(.defaultAction).disabled(asking.waiting || code.isBlank || password.isEmpty)
        } told: { if asking.outcome != .none, !asking.waiting { OutcomeLine(outcome: asking.outcome) } }
        .onDisappear {
            chooser.close()
            Task { await model.part() }
        }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func go() {
        guard !asking.waiting, !code.isBlank, !password.isEmpty else { return }
        Task {
            await asking(refused: L("Not joined")) {
                try await model.enter(key: code, password: password)
                dismiss()
                return nil
            }
        }
    }
    private func read() {
        Task {
            guard let file = await chooser.file([.pdf]) else { return }
            let found = await Task.detached { (try? Data(contentsOf: file, options: .mappedIfSafe)).flatMap(KeyPage.code(in:)) }.value
            unread = found == nil
            if let found { code = found }
        }
    }
}
