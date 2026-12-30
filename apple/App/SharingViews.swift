import GluonCore
import SwiftUI

/// The people whom the owner has met, below the devices.
struct PeopleSettings: View {
    let model: AppModel
    let sharing: Sharing
    let asking: Asking
    @State private var inviting = false
    @State private var joining = false

    var body: some View {
        Section(L("People you share with")) {
            ForEach(sharing.people) { p in
                LabeledContent {
                    Button(L("Remove")) { Task { await asking.quietly { try await model.forget(p) } } }
                        .disabled(asking.waiting || !sharing.hasNothing(with: p)).accessibilityLabel(L("Remove “\(p.name.visible)”"))
                        .help(sharing.hasNothing(with: p) ? "" : L("While you share items with each other, this person cannot be removed."))
                } label: {
                    Text(verbatim: p.name.visible)
                    if !p.isIn { Text(L("Waiting until this person has confirmed the digits too")).help() }
                }
            }
            if sharing.people.count < Sharing.mostPeople {
                LabeledContent(L("Someone else who uses Gluon")) {
                    HStack {
                        Button(L("Show a Code…")) { inviting = true }
                        Button(L("Enter a Code…")) { joining = true }
                    }.disabled(asking.waiting)
                }
            }
            Text(L("One of you shows a code, and the other enters it. After that you can share single items: open an item, and press “Share…”. Nothing else in your vault can be seen by the other person.")).help()
                .sheet(isPresented: $inviting) { InviteSheet(model: model, kind: .person).guarded() }
                .sheet(isPresented: $joining) { JoinSheet(model: model, kind: .person).guarded() }
        }
    }
}

/// On the page of an item: who else has it, or whose it is.
struct ShareSection: View {
    let model: AppModel
    let desk: Desk
    let item: Item
    /// Only for pictures of it.
    var showing: Sharing?
    private var sharing: Sharing { showing ?? model.sharing }

    init(model: AppModel, desk: Desk, item: Item, sharing: Sharing? = nil) { (self.model, self.desk, self.item, showing) = (model, desk, item, sharing) }

    var body: some View {
        let theirs = sharing.received(item.id), given = sharing.given(item.id)
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Sharing")).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            if let theirs { received(theirs) } else {
                if given.isEmpty { Text(L("Only you have this item.")).help() } else {
                    VStack(spacing: 0) {
                        ForEach(given, id: \.self) { s in
                            FieldRow(name(s), last: s == given.last) { Text(s.role.name) } action: {
                                if s.role != .none {
                                    TextButton(L("Take Back")) { if !isRepeat { desk.takeBack(s) } }.disabled(!desk.canSave).accessibilityLabel(L("Take the item back from “\(name(s))”")).fixedSize()
                                }
                            }
                        }
                    }
                }
                SideButton(L("Share…"), "person.badge.plus") { desk.share() }.disabled(!desk.canSave)
            }
        }
        .padding(.top, 22).frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func received(_ s: Sharing.Share) -> some View {
        Text(s.role == .changes ? L("This item belongs to “\(name(s))”. What you change here, they get too.") : L("This item belongs to “\(name(s))”. You can only read it. What you change here stays on your devices."))
            .fixedSize(horizontal: false, vertical: true)
        if model.sync?.kept.contains(item.id) == true {
            Label(L("You changed this item, so you no longer see what “\(name(s))” changes."), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            SideButton(L("Use Their Version…")) { desk.follow() }.disabled(!desk.canSave)
        }
        Text(L("vlt and automatic rules cannot use an item of someone else.")).help()
    }

    private func name(_ s: Sharing.Share) -> String { sharing.person(s.person)?.name.visible ?? L("Unknown") }
}

extension Sharing.Role {
    var name: String {
        switch self {
        case .none: L("Being taken back")
        case .reads: L("Can read it")
        case .changes: L("Can read and change it")
        }
    }
}

struct ShareSheet: View {
    let model: AppModel
    let item: Item
    private let people: [Sharing.Person]
    let openSettings: () -> Void
    @State private var person: Data?
    @State private var role = Sharing.Role.reads
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    /// Pictures say who is known.
    init(model: AppModel, item: Item, sharing: Sharing? = nil, openSettings: @escaping () -> Void) {
        (self.model, self.item, self.openSettings) = (model, item, openSettings)
        people = Self.possible(sharing ?? model.sharing, item)
        _asking = State(initialValue: model.newAsking())
        _person = State(initialValue: people.first?.id)
    }

    /// Who has confirmed, and can take one more.
    private static func possible(_ all: Sharing, _ item: Item) -> [Sharing.Person] {
        all.people.filter { p in p.isIn && (all.given.contains { ($0.item, $0.person) == (item.id, p.id) } || all.given.count { $0.person == p.id } < Sharing.mostItems) }
    }

    var body: some View {
        SheetPage(title: L("Share “\(item.shortName)”"), width: 520) {
            if people.isEmpty {
                Text(L("There is nobody yet whom you can share this with. In the settings, under “Devices”, you and the other person first make sure that you have found each other.")).fixedSize(horizontal: false, vertical: true)
            } else {
                EditRow(L("Person")) {
                    Picker(L("Person"), selection: $person) { ForEach(people) { Text(verbatim: $0.name.visible).tag(Optional($0.id)) } }.labelsHidden()
                }
                EditRow(L("They can")) { Segments(name: L("They can"), all: [(.reads, L("Read")), (.changes, L("Read and Change"))], value: $role) }
                Text(sentences(L("They see everything in this item, the notes too."), item.passkeys.isEmpty ? "" : L("That includes its passkeys, with which they can sign in as you."))).fixedSize(horizontal: false, vertical: true)
                Text(L("You can take it back later. But whoever has seen a password can go on using it until you change it at the site.")).help()
                Text(L("This is a trial. Until experts have checked the encryption, share only made-up passwords.")).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction)
            if people.isEmpty {
                MainButton(L("Open Settings…"), key: "↩") {
                    dismiss()
                    openSettings()
                }.keyboardShortcut(.defaultAction)
            } else { MainButton(L("Share"), key: "↩", busy: asking.waiting, action: share).keyboardShortcut(.defaultAction).disabled(asking.waiting || person == nil) }
        } told: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func share() {
        guard let person else { return }
        Task {
            await asking(refused: L("Not shared")) { [role] in
                try await model.share(item.id, with: person, role)
                dismiss()
                model.asking.say(L("Shared. It arrives when Gluon is open on the other side"))
                return nil
            }
        }
    }
}
