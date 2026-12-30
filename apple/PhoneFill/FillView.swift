import GluonCore
import SwiftUI

struct FillView: View {
    let model: FillModel
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            content.navigationTitle("Fill in from Gluon").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        }
        .tint(Color.mark)
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .looking: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .choices(let all):
            List {
                Section { ForEach(all) { c in Button { model.fill(c) } label: { ChoiceRow(choice: c) } } } footer: { TrialNote().padding(.top, 8) }
            }
        case .stopped(let why, let canRetry):
            VStack(spacing: 20) {
                Text(why).multilineTextAlignment(.center)
                if canRetry { Button("Try again") { model.look() }.buttonStyle(.borderedProminent).tint(Color.fill).controlSize(.large) }
            }
            .padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct ChoiceRow: View {
    let choice: FillModel.Choice

    var body: some View {
        let (title, user, picture) = switch choice {
        case .login(let l): (l.title, l.username, "person.crop.circle")
        case .passkey(let k): (k.title, k.user, "person.badge.key")
        }
        HStack(spacing: 14) {
            Image(systemName: picture).foregroundStyle(Color.mark).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if title.isBlank { Text("No name") } else { Text(verbatim: title.visible) }
                HStack(spacing: 6) {
                    if case .passkey = choice { Text("Passkey") }
                    if !user.isBlank { Text(verbatim: user.visible).truncationMode(.middle) }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1).foregroundStyle(Color.primary)
        }
        .padding(.vertical, 2).accessibilityElement(children: .combine)
    }
}
