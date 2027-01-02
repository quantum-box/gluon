import CoreImage.CIFilterBuiltins
import GluonCore
import SwiftUI

/// The phone that may say yes when nobody is at the Mac.
struct PhoneSettings: View {
    let model: AppModel
    @State private var adding = false
    @State private var asking: Asking

    /// Only for pictures of it.
    private let showing: PhoneState?

    init(model: AppModel, showing: PhoneState? = nil) {
        (self.model, self.showing) = (model, showing)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Section {
            if let phone = showing ?? model.phone, phone.possible {
                if let name = phone.name {
                    LabeledContent(L("Phone that can answer")) {
                        HStack {
                            Text(verbatim: name).foregroundStyle(Color.soft)
                            Button(L("Remove")) { Task { await asking.quietly { try await model.removePhone() } } }
                        }
                    }
                    LabeledContent(L("Questions while locked")) {
                        Text(phone.opens ? L("You can allow one request at a time") : L("Works after you next open the vault with your master password")).foregroundStyle(phone.opens ? Color.soft : Color.warn)
                    }
                } else {
                    LabeledContent(L("Phone that can answer")) {
                        Button(L("Add a Phone…")) { adding = true }.disabled(model.phase != .open)
                    }
                    if model.phase != .open { Text(L("To add one, unlock the vault first.")).styled(.callout).foregroundStyle(Color.warn) }
                }
            } else { Text(L("This Gluon was built without the feature for connecting a phone.")).foregroundStyle(Color.soft) }
        } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        Section {
            Text(L("When the terminal or an AI asks for a secret with vlt read, the question appears on your phone as well as on your Mac. You answer with your face or finger, and the first answer counts.")).help()
            Text(L("Even while your Mac is locked, allowing a request on your phone hands over just that one secret, and then the vault closes at once. To other programs it looks as if it stayed locked.")).help()
            Text(L("The questions are encrypted and go through a relay server. The server can see only their size, the time, and the address they come from.")).help()
        }
        .task { await model.refreshPhone() }
        .onChange(of: model.phase) { Task { await model.refreshPhone() } }
        .sheet(isPresented: $adding) { PairSheet(model: model).guarded() }
    }
}

struct PairSheet: View {
    let model: AppModel
    @State private var code: String?
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    /// Tests give the code.
    init(model: AppModel, code: String? = nil) {
        self.model = model
        _code = State(initialValue: code)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: L("Add a phone"), width: 460) {
            Text(L("Open “\(Edition.name)” on your phone (Android or iPhone) and scan this QR code. After that, you confirm on this Mac that it is you.")).fixedSize(horizontal: false, vertical: true)
            if let picture = code.flatMap(Self.picture) {
                Image(nsImage: picture).interpolation(.none).resizable().frame(width: 220, height: 220).padding(12).background(.white, in: .rect(cornerRadius: 8))
                    .frame(maxWidth: .infinity).accessibilityLabel(L("QR code to scan with your phone"))
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 244) }
            Text(L("It stops working after 5 minutes. Do not show this QR code to anyone else.")).help()
        } buttons: { SideButton(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction) } told: {
            if asking.outcome != .none, !asking.waiting { OutcomeLine(outcome: asking.outcome) }
        }
        .task {
            guard code == nil else { return }
            await asking(refused: L("Not registered. Please start again")) {
                code = try await model.startPairing()
                try await model.finishPairing()
                dismiss()
                return nil
            }
        }
        .onDisappear { if model.phone?.name == nil { Task { try? await model.removePhone() } } }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    nonisolated static func picture(_ code: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(code.utf8)
        guard let image = f.outputImage else { return nil }
        let r = NSCIImageRep(ciImage: image)
        let out = NSImage(size: r.size)
        out.addRepresentation(r)
        return out
    }
}
