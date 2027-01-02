import GluonCore
import SwiftUI

/// Everything that could be better about the passwords, by what is wrong.
struct CheckPage: View {
    let model: VaultModel

    private struct Finding: Identifiable {
        let id: Int
        let name: LocalizedStringKey
        let why: LocalizedStringKey
        let picture: String
        let items: [Item]
    }
    private var findings: [Finding] {
        func those(_ fits: (Item, Review) -> Bool) -> [Item] { model.items.filter { !$0.damaged && !$0.shelf.isAway && fits($0, model.reviews[$0.id] ?? Review()) } }
        return [
            Finding(id: 0, name: "Found in a leak", why: "Anybody can try these. Change them first.", picture: "exclamationmark.shield", items: those { $1.isLeaked }),
            Finding(id: 1, name: "Used more than once", why: "If one site leaks it, the others are open too.", picture: "square.on.square", items: those { $1.others > 0 }),
            Finding(id: 2, name: "Easy to guess", why: "Make a new one at the site, and save it here.", picture: "lock.open", items: those { $1.isWeak }),
            Finding(id: 3, name: "Site without encryption", why: "If the site has an https address, save that one.", picture: "network.slash", items: those { i, _ in i.openSite != nil }),
            Finding(id: 4, name: "Could use one-time codes", why: "Nothing is wrong, but two-step sign-in makes them safer.", picture: "clock.badge.checkmark", items: those { $1.lacksCode }),
        ].filter { !$0.items.isEmpty }
    }

    var body: some View {
        let all = findings
        List {
            ForEach(all) { f in
                Section {
                    ForEach(f.items) { i in NavigationLink(value: Stop.item(i.id)) { ItemRow(item: i) } }
                } header: {
                    HStack {
                        Label(f.name, systemImage: f.picture)
                        Spacer()
                        Text(verbatim: String(f.items.count)).monospacedDigit()
                    }
                } footer: { Text(f.why) }
            }
            if !model.findsLeaks { Section {} footer: { Text("Leaks aren’t looked for. You can turn that on in Settings.") } }
        }
        .overlay { if all.isEmpty { ContentUnavailableView("Nothing to improve", systemImage: "checkmark.shield") } }
        .navigationTitle("Security check").navigationBarTitleDisplayMode(.inline)
        .onAppear { model.touched() }
    }
}
