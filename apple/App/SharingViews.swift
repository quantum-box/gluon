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
            Text(L("One of you shows a code, and the other enters it. After that you can share an item, or a whole vault with all that is in it. Nothing else can be seen by the other person.")).help()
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
            if space.isTheirs { inTheirs } else if let theirs { received(theirs) } else {
                if !sharing.given(space).isEmpty { Text(L("Whoever has the vault “\(space.name.short(24))” has this item too: \(sharing.given(space).map(whole).listed).")).fixedSize(horizontal: false, vertical: true) }
                if given.isEmpty { if sharing.given(space).isEmpty { Text(L("Only you have this item.")).help() } } else {
                    VStack(spacing: 0) {
                        ForEach(given, id: \.self) { s in
                            FieldRow(name(s), last: s == given.last) { Text(s.says) } action: {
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
        Text(s.programs ? L("“\(name(s))” lets vlt and automatic rules use it here.") : L("vlt and automatic rules cannot use it here, because “\(name(s))” has not allowed that.")).help()
    }

    private var space: Space { model.space(of: item) ?? Space(id: item.shelf.space) }
    private func whole(_ w: Sharing.Whole) -> String { sharing.person(w.person)?.name.visible ?? L("Unknown") }
    @ViewBuilder private var inTheirs: some View {
        if let w = sharing.received(space) {
            Text(w.role == .changes ? L("This item is in a vault of “\(whole(w))”. What you change here, everybody gets who has the vault.") : L("This item is in a vault of “\(whole(w))”. You can only read it. To have one of your own, duplicate it."))
                .fixedSize(horizontal: false, vertical: true)
            if model.sync?.kept.contains(item.id) == true {
                Label(L("You changed this item, so you no longer see what “\(whole(w))” changes."), systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                SideButton(L("Use Their Version…")) { desk.follow() }.disabled(!desk.canSave)
            }
            Text(w.programs ? L("“\(whole(w))” lets vlt and automatic rules use it here.") : L("vlt and automatic rules cannot use it here, because “\(whole(w))” has not allowed that.")).help()
        } else { Text(L("This item was in a vault that is no longer shared with you. It stays as it was, and nobody gets what you change.")).fixedSize(horizontal: false, vertical: true) }
    }
    private func name(_ s: Sharing.Share) -> String { sharing.person(s.person)?.name.visible ?? L("Unknown") }
}

extension Sharing.Share { var says: String { role.says(programs) } }
extension Sharing.Whole { var says: String { role.says(programs) } }
private extension Sharing.Role {
    func says(_ programs: Bool) -> String {
        switch self {
        case .none: L("Being taken back")
        case .reads: programs ? L("Can read it, and let programs use it") : L("Can read it")
        case .changes: programs ? L("Can read and change it, and let programs use it") : L("Can read and change it")
        }
    }
}

struct ShareSheet: View {
    let model: AppModel
    let item: Item
    private let people: [Sharing.Person]
    let openSettings: () -> Void
    @State private var person: Data?
    /// What they have now, to begin with.
    private let given: [Sharing.Share]
    @State private var role: Sharing.Role
    @State private var programs: Bool
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    /// Pictures say who is known.
    init(model: AppModel, item: Item, sharing: Sharing? = nil, openSettings: @escaping () -> Void) {
        (self.model, self.item, self.openSettings) = (model, item, openSettings)
        people = Self.possible(sharing ?? model.sharing, item)
        given = (sharing ?? model.sharing).given(item.id).filter { $0.role != .none }
        let now = given.first { [people] in $0.person == people.first?.id }
        _role = State(initialValue: now?.role ?? .reads)
        _programs = State(initialValue: now?.programs ?? false)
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
                if item.kind != .note {
                    EditRow(L("Programs")) { Toggle(L("vlt and automatic rules may use it there"), isOn: $programs).toggleStyle(.checkbox) }
                    if programs { Text(L("They decide there for which programs. Gluon keeps to what you choose here, but whoever can read a password can also hand it to a program by themselves.")).help() }
                }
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
        .onChange(of: person) {
            let now = given.first { $0.person == person }
            (role, programs) = (now?.role ?? .reads, now?.programs ?? false)
        }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func share() {
        guard let person else { return }
        Task {
            await asking(refused: L("Not shared")) { [role, programs] in
                try await model.share(item.id, with: person, role, programs: programs)
                dismiss()
                model.asking.say(L("Shared. It arrives when Gluon is open on the other side"))
                return nil
            }
        }
    }
}

/// A vault with all that is in it, also what comes into it later: who has it, and who else is to have it.
struct ShareSpaceSheet: View {
    let model: AppModel
    let desk: Desk
    let space: Space
    let openSettings: () -> Void
    private let sharing: Sharing
    private let people: [Sharing.Person]
    @State private var person: Data?
    @State private var role: Sharing.Role
    @State private var programs: Bool
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    /// Pictures say who is known.
    init(model: AppModel, desk: Desk, space: Space, sharing: Sharing? = nil, openSettings: @escaping () -> Void) {
        let all = sharing ?? model.sharing, people = all.possible(for: space), given = all.given(space)
        (self.model, self.desk, self.space, self.openSettings, self.sharing, self.people) = (model, desk, space, openSettings, all, people)
        // Most likely someone who does not have it yet.
        let first = people.first { p in !given.contains { $0.person == p.id } } ?? people.first, now = given.first { $0.person == first?.id && $0.role != .none }
        _person = State(initialValue: first?.id)
        _role = State(initialValue: now?.role ?? .reads)
        _programs = State(initialValue: now?.programs ?? false)
        _asking = State(initialValue: model.newAsking())
    }

    private var given: [Sharing.Whole] { sharing.given(space) }
    private func name(_ w: Sharing.Whole) -> String { sharing.person(w.person)?.name.visible ?? L("Unknown") }

    var body: some View {
        SheetPage(title: L("Share “\(space.name.short(24))”"), width: 520) {
            if !given.isEmpty {
                VStack(spacing: 0) {
                    ForEach(given, id: \.self) { w in
                        FieldRow(name(w), last: w == given.last) { Text(w.says) } action: {
                            if w.role != .none {
                                TextButton(L("Take Back")) {
                                    dismiss()
                                    desk.takeBack(w, space)
                                }.disabled(asking.waiting).accessibilityLabel(L("Take the vault back from “\(name(w))”")).fixedSize()
                            }
                        }
                    }
                }
            }
            if people.isEmpty {
                Text(L("There is nobody yet whom you can share this with. In the settings, under “Devices”, you and the other person first make sure that you have found each other.")).fixedSize(horizontal: false, vertical: true)
            } else {
                EditRow(L("Person")) {
                    Picker(L("Person"), selection: $person) { ForEach(people) { Text(verbatim: $0.name.visible).tag(Optional($0.id)) } }.labelsHidden()
                }
                EditRow(L("They can")) { Segments(name: L("They can"), all: [(.reads, L("Read")), (.changes, L("Read and Change"))], value: $role) }
                EditRow(L("Programs")) { Toggle(L("vlt and automatic rules may use it there"), isOn: $programs).toggleStyle(.checkbox) }
                Text(L("They see everything in this vault, also notes, passkeys and what you add to it later. Files are not shared.")).fixedSize(horizontal: false, vertical: true)
                Text(role == .changes ? L("They can also add items and move yours to the trash, where you can take them out again.") : L("They cannot add, change or delete anything in it.")).help()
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
        .onChange(of: person) {
            let now = given.first { $0.person == person && $0.role != .none }
            (role, programs) = (now?.role ?? .reads, now?.programs ?? false)
        }
        .onChange(of: model.phase) { if model.phase != .open { dismiss() } }
    }

    private func share() {
        guard let person else { return }
        Task {
            await asking(refused: L("Not shared")) { [space, role, programs] in
                try await model.share(space, with: person, role, programs: programs)
                dismiss()
                model.asking.say(L("Shared. It arrives when Gluon is open on the other side"))
                return nil
            }
        }
    }
}
