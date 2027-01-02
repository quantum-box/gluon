import GluonCore
import SwiftUI

struct FillView: View {
    let model: FillModel
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            content.navigationTitle(model.saves ? Text("Save in Gluon") : Text("Fill in from Gluon")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        }
        .tint(Color.mark)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .looking: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .choices(let all):
            List {
                Section { ForEach(all) { c in Button { model.fill(c) } label: { ChoiceRow(choice: c) } } } header: { if let s = model.suggestedFor { Text("Saved for \(s). Check that this is the site you are on.") } } footer: { TrialNote().padding(.top, 8) }
            }
        case .offer(let site, let user, let isPasskey): OfferView(site: site, user: user, isPasskey: isPasskey, save: model.look)
        case .replace(let all):
            List {
                Section {
                    ForEach(all) { l in Button { model.keep(l) } label: { ChoiceRow(choice: .login(l)) } }
                } header: { Text("Change the password of") } footer: { Text("The old password stays in the item.") }
                Section { Button("Save as a new item", systemImage: "plus") { model.keep(nil) } } footer: { TrialNote().padding(.top, 8) }
            }
        case .cards(let all):
            List {
                Section {
                    ForEach(all) { i in
                        Button { model.open(i) } label: {
                            Row(title: i.title, detail: i.kind.name, picture: i.kind == .card ? "creditcard" : "house")
                        }
                    }
                } footer: { TrialNote().padding(.top, 8) }
            }
        case .pieces(let item, let all):
            List {
                Section { ForEach(all) { p in Button(p.name) { model.insert(p) } } } header: { Text(verbatim: item.name) } footer: {
                    Text("One text at a time. Put it only into pages and apps that you trust.")
                }
            }
        case .sending:
            VStack(spacing: 16) {
                ProgressView()
                Text("Saved. Sending it to your other devices…").multilineTextAlignment(.center)
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .stopped(let why, let canRetry):
            VStack(spacing: 20) {
                Text(why).multilineTextAlignment(.center)
                if canRetry { Button("Try again") { model.look() }.buttonStyle(.borderedProminent).tint(Color.fill).controlSize(.large) }
            }
            .padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// What would be saved, and where. Nothing happens before the owner agrees.
private struct OfferView: View {
    let site: String, user: String
    let isPasskey: Bool
    let save: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: isPasskey ? "person.badge.key" : "key").font(.largeTitle).foregroundStyle(Color.mark).accessibilityHidden(true)
            Text(isPasskey ? "Make a passkey and save it?" : "Save this password?").font(.title3.bold())
            VStack(spacing: 4) {
                Text(verbatim: site.visible)
                if user.isBlank { Text("Without a user name").foregroundStyle(.secondary) } else { Text(verbatim: user.visible).foregroundStyle(.secondary).truncationMode(.middle) }
            }
            .lineLimit(2).multilineTextAlignment(.center)
            Button(action: save) { Text("Save").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).tint(Color.fill).controlSize(.large)
            TrialNote()
        }
        .padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ChoiceRow: View {
    let choice: FillModel.Choice

    var body: some View {
        switch choice {
        case .login(let l): Row(title: l.title, detail: l.username, picture: "person.crop.circle")
        case .passkey(let k): Row(title: k.title, detail: k.user, picture: "person.badge.key", isPasskey: true)
        }
    }
}

private struct Row: View {
    let title: String, detail: String, picture: String
    var isPasskey = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: picture).foregroundStyle(Color.mark).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if title.isBlank { Text("No name") } else { Text(verbatim: title.visible) }
                HStack(spacing: 6) {
                    if isPasskey { Text("Passkey") }
                    if !detail.isBlank { Text(verbatim: detail.visible).truncationMode(.middle) }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1).foregroundStyle(Color.primary)
        }
        .padding(.vertical, 2).accessibilityElement(children: .combine)
    }
}
