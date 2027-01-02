import CoreImage.CIFilterBuiltins
import GluonCore
import SwiftUI

/// The people whom the owner has met, below the devices.
struct PeopleSection: View {
    let sync: PhoneSync
    let sharing: Sharing

    var body: some View {
        Section {
            ForEach(sharing.people) { p in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: p.name.visible)
                        if !p.isIn { Text("Waiting until they have confirmed the digits too").font(.subheadline).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 8)
                    if sharing.hasNothing(with: p) {
                        Button("Remove", role: .destructive) { Task { await sync.forget(p) } }.buttonStyle(.borderless).disabled(sync.working).accessibilityLabel("Remove “\(p.name.visible)”")
                    }
                }
            }
            if sharing.people.count < Sharing.mostPeople { NavigationLink("Add someone") { MeetPage(sync: sync) } }
        } header: { Text("People you share with") } footer: {
            Text("First you and the other person make sure that you have found each other. After that you can share an item, or a whole vault with all that is in it. They can’t see anything else.")
        }
    }
}

/// Two people find each other: one shows a code, the other reads it, and both compare the digits.
struct MeetPage: View {
    let sync: PhoneSync
    @Environment(\.dismiss) private var dismiss
    @State private var shows: Bool?
    @State private var name = ""

    /// Pictures say which side it is.
    init(sync: PhoneSync, shows: Bool? = nil) {
        self.sync = sync
        _shows = State(initialValue: shows)
    }

    var body: some View {
        Form {
            if let d = sync.personDigits { compare(d) } else {
                switch shows {
                case nil: choice
                case true?: code
                case false?: read
                }
            }
            if let p = sync.problem { Section { Problem(text: p) } }
        }
        .navigationTitle("Add someone").navigationBarTitleDisplayMode(.inline)
        .onDisappear { sync.cancel() }
    }

    @ViewBuilder private var choice: some View {
        Section {
            Button("Show a code", systemImage: "qrcode") {
                shows = true
                Task { await sync.invitePerson() }
            }
            Button("Read their code", systemImage: "qrcode.viewfinder") { shows = false }
        } footer: { Text("One of you shows a code, and the other reads it. Nothing is shared yet.") }
    }

    @ViewBuilder private var code: some View {
        if let c = sync.personCode {
            Section {
                if let picture = Self.picture(c) {
                    // Scanners want it dark on light.
                    Image(uiImage: picture).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 260).padding(12).background(.white, in: .rect(cornerRadius: 8)).frame(maxWidth: .infinity)
                        .accessibilityLabel("QR code for the other person")
                }
                ShareLink(item: c) { Label("Send the code instead", systemImage: "square.and.arrow.up") }
            } footer: { Text("On an iPhone they choose “Read their code”, and on a Mac “Enter a Code…”. It stops working after 5 minutes. Stay on this page until both of you see six digits.") }
        } else if sync.working { waiting } else { again { await sync.invitePerson() } }
    }

    @ViewBuilder private var read: some View {
        if sync.working { waiting } else {
            CameraSection(found: look)
            Section {
                PasteButton(payloadType: String.self) { found in
                    guard let text = found.first else { return }
                    Task { @MainActor in look(text) }
                }
            } footer: { Text("If they sent you the code, copy it and paste it here.") }
        }
    }
    private func look(_ code: String) { Task { await sync.meetPerson(code) } }

    @ViewBuilder private func compare(_ digits: String) -> some View {
        Section {
            Text("Does the other person see the same digits?")
            Text(verbatim: "\(digits.prefix(3)) \(digits.dropFirst(3))").font(.system(.largeTitle, design: .monospaced).bold()).frame(maxWidth: .infinity).padding(.vertical, 8)
                .accessibilityLabel(digits.map { String($0) }.joined(separator: " "))
        } footer: { Text("If you aren’t together, call each other and read the digits aloud. Don’t send them the same way as the code. If they’re different, somebody may be in between: cancel, and start again.") }
        Section { TextField("Name", text: $name) } footer: { Text("What you call this person. Only you see it.") }
        Section {
            Button("They’re the same") { Task { if await sync.keepPerson(name) { dismiss() } } }
                .frame(maxWidth: .infinity).disabled(sync.working || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {
                sync.cancel()
                shows = nil
            }.frame(maxWidth: .infinity)
        }
    }

    private var waiting: some View { Section { HStack(spacing: 12) { ProgressView(); Text("Waiting for the other person") } } }
    private func again(_ act: @escaping () async -> Void) -> some View { Section { Button("Show a new code") { Task { await act() } } } }

    static func picture(_ code: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(code.utf8)
        guard let image = f.outputImage, let drawn = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: drawn)
    }
}

/// On the page of an item: who else has it, or whose it is.
struct SharingSection: View {
    let model: VaultModel
    let sync: PhoneSync
    let item: Item
    let sharing: Sharing
    @State private var giving = false
    @State private var following = false

    var body: some View {
        Section {
            if space.isTheirs { inTheirs } else if let theirs = sharing.received(item.id) { received(theirs) } else {
                let given = sharing.given(item.id), wholes = sharing.given(space)
                ForEach(wholes, id: \.self) { w in
                    let (who, vault) = (sharing.named(w.person), space.name)
                    Text("Also with “\(who)”, in the vault “\(vault)”.")
                }
                if given.isEmpty, wholes.isEmpty { Text("Only you have this item.").foregroundStyle(.secondary) }
                ForEach(given, id: \.self) { s in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: name(s))
                            Text(s.says).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if s.role != .none {
                            Button("Take back") { Task { await sync.takeBack(s) } }.buttonStyle(.borderless).disabled(sync.working).accessibilityLabel("Take it back from “\(name(s))”")
                        }
                    }
                }
                Button("Share…", systemImage: "person.badge.plus") { giving = true }.disabled(sync.working)
            }
            if !giving, let p = sync.problem { Problem(text: p) }
        } header: { Text("Sharing") }
        .onDisappear { sync.calm() }
        .sheet(isPresented: $giving, onDismiss: sync.calm) { SharePage(model: model, sync: sync, item: item, sharing: sharing) }
        .confirmationDialog("Use their version?", isPresented: $following, titleVisibility: .visible) {
            Button("Use their version", role: .destructive) { Task { await sync.follow(item) } }
        } message: { Text("What you changed in this item is lost.") }
    }

    private var space: Space { model.spaces.first { $0.id == item.shelf.space } ?? Space(id: item.shelf.space) }
    @ViewBuilder private var inTheirs: some View {
        if let w = sharing.received(space) {
            let name = sharing.named(w.person)
            Text(w.role == .changes ? "This item is in a vault of “\(name)”. What you change, everybody gets who has the vault." : "This item is in a vault of “\(name)”. You can only read it. To have one of your own, duplicate it.")
            if sync.state?.kept.contains(item.id) == true {
                Problem(text: String(localized: "You changed this item, so you no longer see what “\(name)” changes."))
                Button("Use their version…") { following = true }.disabled(sync.working)
            }
        } else { Text("This item was in a vault that is no longer shared with you. It stays as it was, and nobody gets what you change.") }
    }
    @ViewBuilder private func received(_ s: Sharing.Share) -> some View {
        Text(s.role == .changes ? "This item belongs to “\(name(s))”. What you change, they get too." : "This item belongs to “\(name(s))”. You can only read it. What you change stays on your devices.")
        if sync.state?.kept.contains(item.id) == true {
            Problem(text: String(localized: "You changed this item, so you no longer see what “\(name(s))” changes."))
            Button("Use their version…") { following = true }.disabled(sync.working)
        }
    }
    private func name(_ s: Sharing.Share) -> String { sharing.named(s.person) }
}

private extension Sharing {
    func named(_ person: Data) -> String { self.person(person)?.name.visible ?? String(localized: "Unknown") }
}

private extension Sharing.Share { var says: LocalizedStringKey { role.says(programs) } }
private extension Sharing.Whole { var says: LocalizedStringKey { role.says(programs) } }
private extension Sharing.Role {
    func says(_ programs: Bool) -> LocalizedStringKey {
        switch self {
        case .none: "Being taken back"
        case .reads: programs ? "Can read it, and let programs use it" : "Can read it"
        case .changes: programs ? "Can read and change it, and let programs use it" : "Can read and change it"
        }
    }
}

struct SharePage: View {
    let model: VaultModel
    let sync: PhoneSync
    let item: Item
    /// Who has confirmed, and can take one more.
    private let people: [Sharing.Person]
    /// What they have now, to begin with.
    private let given: [Sharing.Share]
    @State private var person: Data?
    @State private var role: Sharing.Role
    @State private var programs: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: VaultModel, sync: PhoneSync, item: Item, sharing: Sharing) {
        (self.model, self.sync, self.item) = (model, sync, item)
        let given = sharing.given(item.id).filter { $0.role != .none }
        let people = sharing.people.filter { p in p.isIn && (sharing.given(item.id).contains { $0.person == p.id } || sharing.given.count { $0.person == p.id } < Sharing.mostItems) }
        (self.given, self.people) = (given, people)
        let now = given.first { $0.person == people.first?.id }
        _person = State(initialValue: people.first?.id)
        _role = State(initialValue: now?.role ?? .reads)
        _programs = State(initialValue: now?.programs ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                if people.isEmpty {
                    Section { Text("There’s nobody yet whom you can share this with. In Settings, choose “Sync with your Mac”, then “Add someone”. The other person has to confirm the digits too.") }
                } else {
                    Section {
                        Picker("Person", selection: $person) { ForEach(people) { Text(verbatim: $0.name.visible).tag(Optional($0.id)) } }
                        Picker("They can", selection: $role) {
                            Text("Read").tag(Sharing.Role.reads)
                            Text("Read and change").tag(Sharing.Role.changes)
                        }
                    } footer: { item.passkeys.isEmpty ? Text("They see everything in this item, the notes too.") : Text("They see everything in this item, the notes too. That includes its passkeys, with which they can sign in as you.") }
                    if item.kind != .note {
                        Section { Toggle("Let vlt and automatic rules use it on their Mac", isOn: $programs) } footer: {
                            if programs { Text("They decide there for which programs. Whoever can read a password can also hand it to a program by themselves.") }
                        }
                    }
                    if let p = sync.problem { Section { Problem(text: p) } }
                    Section {
                        Button("Share", action: share).frame(maxWidth: .infinity).disabled(sync.working || person == nil)
                    } footer: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("You can take it back later. But whoever has seen a password can go on using it until you change it at the site.")
                            Text("Sharing is a trial. Until experts have checked the encryption, share only made-up passwords.")
                        }
                    }
                }
            }
            .navigationTitle(Text("Share “\(item.name)”")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .interactiveDismissDisabled(sync.working)
        .onChange(of: person) {
            let now = given.first { $0.person == person }
            (role, programs) = (now?.role ?? .reads, now?.programs ?? false)
        }
        .onChange(of: model.step) { if model.step != .open { dismiss() } }
    }

    private func share() {
        guard let p = people.first(where: { $0.id == person }) else { return }
        Task {
            guard await sync.share(item, with: p, role, programs: programs) else { return }
            dismiss()
            model.tell(String(localized: "Shared. It arrives when Gluon is open on the other side."))
        }
    }
}

/// A vault with all that is in it, also what comes into it later: who has it, and who else is to have it.
struct ShareSpacePage: View {
    let model: VaultModel
    let sync: PhoneSync
    let space: Space
    /// Pictures say who is known.
    var showing: Sharing?
    @State private var person: Data?
    @State private var role: Sharing.Role
    @State private var programs: Bool
    @Environment(\.dismiss) private var dismiss

    private var sharing: Sharing { showing ?? sync.sharing ?? Sharing() }
    private var people: [Sharing.Person] { sharing.possible(for: space) }

    init(model: VaultModel, sync: PhoneSync, space: Space, sharing: Sharing? = nil) {
        (self.model, self.sync, self.space, showing) = (model, sync, space, sharing)
        let all = sharing ?? sync.sharing ?? Sharing(), people = all.possible(for: space), given = all.given(space)
        // Most likely someone who does not have it yet.
        let first = people.first { p in !given.contains { $0.person == p.id } } ?? people.first
        let now = given.first { $0.person == first?.id && $0.role != .none }
        _person = State(initialValue: first?.id)
        _role = State(initialValue: now?.role ?? .reads)
        _programs = State(initialValue: now?.programs ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                let given = sharing.given(space)
                if !given.isEmpty {
                    Section("They have it") {
                        ForEach(given, id: \.self) { w in
                            let who = sharing.named(w.person)
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: who)
                                    Text(w.says).font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if w.role != .none {
                                    Button("Take back") { Task { await sync.takeBack(w) } }.buttonStyle(.borderless).disabled(sync.working).accessibilityLabel("Take it back from “\(who)”")
                                }
                            }
                        }
                    }
                }
                if people.isEmpty {
                    Section { Text("There’s nobody yet whom you can share this with. In Settings, choose “Sync with your Mac”, then “Add someone”. The other person has to confirm the digits too.") }
                } else {
                    Section {
                        Picker("Person", selection: $person) { ForEach(people) { Text(verbatim: $0.name.visible).tag(Optional($0.id)) } }
                        Picker("They can", selection: $role) {
                            Text("Read").tag(Sharing.Role.reads)
                            Text("Read and change").tag(Sharing.Role.changes)
                        }
                    } footer: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("They see everything in this vault, also notes, passkeys and what you add to it later. Files aren’t shared.")
                            if role == .changes { Text("They can also add items and move yours to the trash, where you can take them out again.") }
                        }
                    }
                    Section { Toggle("Let vlt and automatic rules use it on their Mac", isOn: $programs) }
                    if let p = sync.problem { Section { Problem(text: p) } }
                    Section {
                        Button("Share", action: share).frame(maxWidth: .infinity).disabled(sync.working || person == nil)
                    } footer: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("You can take it back later. But whoever has seen a password can go on using it until you change it at the site.")
                            Text("Sharing is a trial. Until experts have checked the encryption, share only made-up passwords.")
                        }
                    }
                }
            }
            .navigationTitle(Text("Share “\(space.name)”")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .interactiveDismissDisabled(sync.working)
        .onDisappear { sync.calm() }
        .onChange(of: person) {
            let now = sharing.given(space).first { $0.person == person && $0.role != .none }
            (role, programs) = (now?.role ?? .reads, now?.programs ?? false)
        }
        .onChange(of: model.step) { if model.step != .open { dismiss() } }
    }

    private func share() {
        guard let p = people.first(where: { $0.id == person }) else { return }
        Task {
            guard await sync.share(space, with: p, role, programs: programs) else { return }
            dismiss()
            model.tell(String(localized: "Shared. It arrives when Gluon is open on the other side."))
        }
    }
}
