import GluonCore
import SwiftUI

/// The owner's other devices.
struct SyncSettings: View {
    let model: AppModel
    @State private var adding = false
    @State private var joining = false
    @State private var making = false
    @State private var entering = false
    @State private var key: ShownKey?
    @State private var choosing: Choosing?
    @State private var asking: Asking

    /// Only for pictures of it.
    private let showing: SyncState?
    private let people: Sharing?

    private struct Choosing: Identifiable { let id: Data }
    private struct ShownKey: Identifiable { let id: String }

    init(model: AppModel, showing: SyncState? = nil, people: Sharing? = nil) {
        (self.model, self.showing, self.people) = (model, showing, people)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Section {
            if let sync = showing ?? model.sync {
                switch sync.situation {
                case .off: off
                case .waiting: waiting
                case .outdated: outdated
                case .on: on(sync)
                }
            } else { Text(L("To see your devices, unlock the vault first.")).foregroundStyle(Color.warn) }
        } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        if let sync = showing ?? model.sync, sync.situation == .on {
            conflicts(sync)
            if sync.devices.contains(where: { $0.isThis && $0.manages }) { secretKey(sync.key) }
            PeopleSettings(model: model, sharing: people ?? model.sharing, asking: asking)
        }
        Section {
            Label(L("This is a trial. Until experts have checked the encryption, keep only passwords that you could replace in a vault that you sync between devices, and keep them in 1Password too."), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            Text(L("Each device has its own vault, with its own password. The sync server keeps only what is encrypted. It can see how many devices there are, when and how much they send, and the addresses they come from.")).help()
            Text(L("If you lose all your devices, you can start again with your Secret Key and your master password. Without them, you need a backup.")).help()
        }
        .task {
            while !Task.isCancelled { // the time of the last exchange goes on by itself
                await model.refreshSync()
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .onChange(of: model.phase) { Task { await model.refreshSync() } }
        .sheet(isPresented: $adding) { InviteSheet(model: model).guarded() }
        .sheet(isPresented: $joining) { JoinSheet(model: model).guarded() }
        .sheet(isPresented: $making) { MakeSecretKeySheet(model: model).guarded() }
        .sheet(isPresented: $entering) { EnterKeySheet(model: model).guarded() }
        .sheet(item: $key) { KeySheet(model: model, code: $0.id).guarded() }
        .sheet(item: $choosing) { ChoiceSheet(model: model, item: $0.id).guarded() }
    }

    @ViewBuilder private var off: some View {
        LabeledContent(L("Your first device")) {
            Button(L("Start Syncing")) { ask(L("Nothing was sent")) {
                try await model.startSync()
                adding = true // that is what one starts for
            } }.disabled(asking.waiting)
        }
        LabeledContent(L("You already sync on another device")) {
            Button(L("Join It…")) { joining = true }.disabled(asking.waiting)
        }
        LabeledContent(L("You have no other device at hand")) {
            Button(L("Use the Secret Key…")) { entering = true }.disabled(asking.waiting)
        }
    }

    @ViewBuilder private var waiting: some View {
        Text(L("Waiting for the other device. Confirm there that both show the same digits, and leave Gluon open on both.")).fixedSize(horizontal: false, vertical: true)
        stop
    }

    @ViewBuilder private var outdated: some View {
        Text(L("You replaced the keys of this vault, so it no longer belongs to your other devices. Stop syncing here, and then join again. On another device, remove the old entry of this Mac.")).fixedSize(horizontal: false, vertical: true)
        stop
    }

    private var stop: some View {
        LabeledContent(L("Syncing on this Mac")) {
            Button(L("Stop")) { Task { await asking.quietly { try await model.stopSync() } } }.disabled(asking.waiting)
        }
    }

    @ViewBuilder private func on(_ sync: SyncState) -> some View {
        let manages = sync.devices.contains { $0.isThis && $0.manages }
        ForEach(sync.devices) { d in
            LabeledContent {
                if d.isThis { Text(L("This Mac")).foregroundStyle(Color.soft) } else if manages {
                    Button(L("Remove")) { ask(L("Not removed")) { try await model.removeDevice(d) } }
                        .disabled(asking.waiting).accessibilityLabel(L("Remove the device \(d.number)"))
                }
            } label: {
                Text(L("Device \(d.number)"))
                if d.byKey { Text(L("Came in with the Secret Key")) }
            }
        }
        if manages {
            LabeledContent(L("Another device")) {
                Button(L("Add a Device…")) { adding = true }.disabled(asking.waiting || sync.trouble == .syncConflicting)
            }
        }
        LabeledContent(L("Last exchange")) { Text(sync.last.map { $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: Texts.now.locale)) } ?? L("Not yet")).foregroundStyle(Color.soft) }
        if let t = sync.trouble {
            Label(t.message, systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            if t == .syncConflicting { Button(L("These Are All My Devices")) { ask(L("Nothing was changed")) { try await model.trustDevices() } }.disabled(asking.waiting) }
        }
        if sync.isNearlyFull { Label(L("The sync server is almost full. Once Gluon is up to date on all your devices, old changes there are cleared by themselves. If this stays, delete items that you no longer need."), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
        if let t = sync.sharing { Label(sentences(L("Something about the items you share with other people did not work."), t.message), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
        if sync.left > 0 { Text(L("\(sync.left) items were left out, because they are damaged or made by a later version.")).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
        stop
    }

    @ViewBuilder private func secretKey(_ state: SyncState.Key) -> some View {
        Section(L("Secret Key")) {
            LabeledContent {
                if state == .ready {
                    Button(L("Show…")) { ask(L("Not shown")) { key = ShownKey(id: try await model.showKey()) } }.disabled(asking.waiting)
                }
                Button(state == .none ? L("Make It…") : L("Make a New One…")) { making = true }.disabled(asking.waiting)
            } label: {
                switch state {
                case .none: Text(L("You have none yet")).foregroundStyle(Color.warn)
                case .waiting: Text(L("Does not work yet. It is being sent"))
                case .ready: Text(L("Works"))
                case .elsewhere: Text(L("Was made on another device"))
                }
            }
            Text(L("With the Secret Key and your master password, you can start on a new device without any other one at hand.")).help()
        }
    }

    @ViewBuilder private func conflicts(_ sync: SyncState) -> some View {
        if !sync.conflicts.isEmpty {
            Section(L("Changed on several devices")) {
                Text(L("Nothing is lost. Until you choose, each device keeps its own version.")).help()
                ForEach(sync.conflicts, id: \.self) { id in
                    LabeledContent {
                        Button(L("Choose…")) { choosing = Choosing(id: id) }.disabled(asking.waiting)
                    } label: { Text(model.items.first { $0.id == id }.map(\.title.visible) ?? L("An item that is not on this Mac")) }
                }
            }
        }
    }

    private func ask(_ refused: String, _ work: @escaping @MainActor () async throws -> Void) {
        Task {
            await asking(refused: refused) {
                try await work()
                return nil
            }
        }
    }
}

/// The digits that both devices show.
private struct Digits: View {
    let digits: String
    let kind: SyncCode.Kind
    @Binding var name: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Do both devices show these digits?"))
            Text(verbatim: "\(digits.prefix(3)) \(digits.dropFirst(3))").styled(.heading, .semibold, mono: true).frame(maxWidth: .infinity).padding(.vertical, 12)
                .accessibilityLabel(digits.map { String($0) }.joined(separator: " "))
            Text(L("If they are different, somebody may be in between. Press “Cancel” and start again.")).help()
            if kind == .person {
                Text(L("If you are not together, call each other and read the digits aloud. Do not send them the same way as the code.")).fixedSize(horizontal: false, vertical: true)
                EditRow(L("Name")) { Plain(L("Name"), $name) }
                Text(L("What you call this person. Only you see it.")).help()
            }
        }
    }
}

/// Adds a device, or a person whom the owner then gives a name.
struct InviteSheet: View {
    let model: AppModel
    let kind: SyncCode.Kind
    @State private var name = ""
    @State private var code: String?
    @State private var digits: String?
    @State private var copied = false
    /// Lets a phone answer the Mac's questions too. Only in the picture: a Mac has no use for it.
    @State private var pair: String?
    /// Lets a phone tell whether the Mac's password was typed there. Only in the picture too.
    @State private var hint: Data?
    /// The device is in, and is a phone that could answer.
    @State private var phone: Bool
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    /// Pictures give the code or the digits.
    init(model: AppModel, kind: SyncCode.Kind = .device, code: String? = nil, digits: String? = nil, phone: Bool = false) {
        _phone = State(initialValue: phone)
        (self.model, self.kind) = (model, kind)
        _code = State(initialValue: code)
        _digits = State(initialValue: digits)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: kind == .device ? L("Add a device") : L("Show a code to someone"), width: 460) {
            if phone { answers } else if let digits { Digits(digits: digits, kind: kind, name: $name) } else {
                Text(kind == .device ? L("On the new device, open Gluon, and choose to join in its settings. A phone scans this QR code. On a Mac, paste the code.") : L("The other person opens Gluon’s settings, chooses “Enter a Code…” under “Devices”, and pastes this code. Send it to them, or show it if you are together.")).fixedSize(horizontal: false, vertical: true)
                if let code, let picture = PairSheet.picture(SyncCode.all(code, phone: pair, hint: hint)) {
                    Image(nsImage: picture).interpolation(.none).resizable().frame(width: 220, height: 220).padding(12).background(.white, in: .rect(cornerRadius: 8))
                        .frame(maxWidth: .infinity).accessibilityLabel(L("QR code to scan with the other device"))
                    Button(copied ? L("Copied") : L("Copy the Code")) {
                        Clip.put(code)
                        copied = true
                    }.frame(maxWidth: .infinity)
                } else { ProgressView().frame(maxWidth: .infinity, minHeight: 244) }
                Text(kind == .device ? L("It stops working after 5 minutes. Do not show this code to anyone else.") : L("It stops working after 5 minutes. Stay in this window until both of you see six digits.")).help()
            }
        } buttons: {
            SideButton(phone ? L("Not Now") : L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction)
            if phone {
                MainButton(L("Let It Answer"), key: "↩", busy: asking.waiting) {
                    Task {
                        await asking(refused: L("Not registered")) {
                            try await model.finishPairing()
                            dismiss()
                            return nil
                        }
                    }
                }.keyboardShortcut(.defaultAction).disabled(asking.waiting)
            } else if digits != nil {
                MainButton(L("They Are the Same"), key: "↩", busy: asking.waiting) {
                    Task {
                        await asking(refused: L("Not added")) {
                            if kind == .device { try await model.admit() } else { try await model.keepPerson(name: name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                            if pair != nil, await model.phoneIsThere() { phone = true } else { dismiss() }
                            return nil
                        }
                    }
                }.keyboardShortcut(.defaultAction).disabled(asking.waiting || kind == .person && name.isBlank)
            }
        } told: { if asking.outcome != .none, !asking.waiting { OutcomeLine(outcome: asking.outcome) } }
        .task {
            guard code == nil, digits == nil else { return }
            await asking.quietly {
                let new = try await kind == .device ? model.invite() : model.invitePerson()
                if kind == .device {
                    hint = try? await model.passwordHint()
                    await model.refreshPhone()
                    // Without it, the phone still joins.
                    if let p = model.phone, p.possible, p.name == nil { pair = try? await model.startPairing() }
                }
                code = new
                digits = try await kind == .device ? model.meet() : model.meetPerson()
            }
        }
        .onDisappear {
            let unfinished = pair != nil && model.phone?.name == nil
            Task {
                await model.part()
                if unfinished { try? await model.removePhone() }
            }
        }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    @ViewBuilder private var answers: some View {
        Text(L("Your phone was added. Your items appear there shortly.")).fixedSize(horizontal: false, vertical: true)
        Text(L("Should it also answer this Mac’s questions?")).styled(.heading, .semibold)
        Text(L("When the terminal or an AI asks for a secret with vlt read, the question appears on your phone as well as on your Mac. You answer with your face or finger, and the first answer counts.")).help()
        Text(L("Even while your Mac is locked, allowing a request on your phone hands over just that one secret, and then the vault closes at once. To other programs it looks as if it stayed locked.")).help()
    }
}

struct JoinSheet: View {
    let model: AppModel
    let kind: SyncCode.Kind
    @State private var name = ""
    @State private var code = ""
    @State private var digits: String?
    @State private var looking = false
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, kind: SyncCode.Kind = .device, digits: String? = nil) {
        (self.model, self.kind) = (model, kind)
        _digits = State(initialValue: digits)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: kind == .device ? L("Join another device") : L("Enter someone’s code"), width: 460) {
            if let digits { Digits(digits: digits, kind: kind, name: $name) } else {
                Text(kind == .person ? L("The other person chooses “Show a Code…” in Gluon’s settings, and sends you the code. Paste it here.") : L("On the device that already syncs, choose “Add a Device…” in Gluon’s settings, and copy the code. Paste it here.")).fixedSize(horizontal: false, vertical: true)
                TextField(L("Code"), text: $code).textFieldStyle(.roundedBorder).styled(.body, mono: true).disabled(looking).onSubmit(look)
                Text(kind == .device ? L("The items of both devices are brought together. Nothing is deleted.") : L("Nothing is shared yet. Each of you decides later which items to share.")).help()
            }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction)
            if digits == nil {
                MainButton(L("Continue"), key: "↩", busy: looking, action: look).keyboardShortcut(.defaultAction).disabled(looking || code.isEmpty)
            } else {
                MainButton(L("They Are the Same"), key: "↩", busy: asking.waiting) {
                    Task {
                        await asking(refused: L("Not joined")) {
                            if kind == .device { try await model.confirmJoin() } else { try await model.keepPerson(name: name.trimmingCharacters(in: .whitespacesAndNewlines)) }
                            dismiss()
                            return nil
                        }
                    }
                }.keyboardShortcut(.defaultAction).disabled(asking.waiting || kind == .person && name.isBlank)
            }
        } told: { if asking.outcome != .none, !asking.waiting { OutcomeLine(outcome: asking.outcome) } }
        .onDisappear { Task { await model.part() } }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func look() {
        guard !looking, !code.isEmpty else { return }
        looking = true
        Task {
            await asking.quietly { digits = try await kind == .device ? model.join(code: code) : model.joinPerson(code: code) }
            (looking, code) = (false, "")
        }
    }
}

/// Which of several versions is to stay.
struct ChoiceSheet: View {
    let model: AppModel
    let item: Data
    @State private var choices: [SyncChoice]?
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, item: Data) {
        (self.model, self.item) = (model, item)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: L("Which version do you want to keep?"), width: 520) {
            Text(L("It replaces the others on all devices. To compare more closely, look at the item on each device first.")).fixedSize(horizontal: false, vertical: true)
            if let choices {
                VStack(spacing: 0) {
                    Hairline()
                    if let mine = model.items.first(where: { $0.id == item }) {
                        FieldRow(L("On this Mac")) { version(mine.title, mine.username, "", nil, choices) }
                    }
                    // What is as in the vault is there already.
                    ForEach(choices.filter { !($0.state == .readable && $0.differences.isEmpty) }) { c in
                        FieldRow(L("Device \(number(c.device))")) {
                            switch c.state {
                            case .readable: version(c.title, c.username, different(c.differences), c, choices)
                            case .deleted: version(L("Deleted there"), "", "", c, choices)
                            case .unreadable: Text(L("Cannot be read here. Look at it on that device.")).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 80) }
        } buttons: { SideButton(L("Decide Later"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction) } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
        .task { await asking.quietly { choices = try await model.choices(item) } }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func number(_ device: Data) -> String { SyncState.Device(id: device, manages: false, isThis: false).number }

    private func version(_ title: String, _ username: String, _ different: String, _ c: SyncChoice?, _ all: [SyncChoice]) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title.visible).fixedSize(horizontal: false, vertical: true)
                if !username.isEmpty { Text(verbatim: username.visible).foregroundStyle(Color.soft) }
                if !different.isEmpty { Text(L("Different: \(different)")).help() }
            }
            Spacer(minLength: 12)
            Button(L("Keep This")) {
                Task {
                    await asking(refused: L("Nothing was changed")) {
                        try await model.choose(item, c, seen: all)
                        dismiss()
                        return nil
                    }
                }
            }.buttonStyle(FittedButton()).disabled(asking.waiting)
        }
    }

    private func different(_ d: SyncChoice.Differences) -> String {
        let names: [(SyncChoice.Differences, String)] = [
            (.title, L("title")), (.username, L("user name")), (.secret, L("password")), (.code, L("one-time code")), (.sites, L("sites")), (.notes, L("notes")),
            (.fields, L("other fields")), (.passkeys, L("passkeys")), (.kind, L("kind")), (.shelf, L("tags and the like")),
        ]
        return names.filter { d.contains($0.0) }.map(\.1).listed
    }
}
