import GluonCore
import SwiftUI

/// All one-time codes at once. A tap copies one.
struct CodesPage: View {
    let model: VaultModel
    @State private var search = ""

    var body: some View {
        NavigationStack {
            Group {
                switch model.step {
                case .open: list
                case .locked: LockedView(model: model)
                case .looking: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .empty, .stuck: ContentUnavailableView("No items", systemImage: "key")
                }
            }
            .navigationTitle("Codes")
        }
    }
    @ViewBuilder private var list: some View {
        let all = model.items.filter { $0.hasCode && !$0.damaged && !$0.shelf.isAway }
        let found = Index(all).found(search)
        List { Section { ForEach(found) { CodeLine(model: model, item: $0) } } footer: { if !found.isEmpty { Text("Tap a code to copy it.") } } }
            .overlay {
                if all.isEmpty {
                    ContentUnavailableView("No one-time codes", systemImage: "clock", description: Text("When a site offers two-step sign-in, edit its item, add a one-time code, and scan the site’s QR code."))
                } else if found.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .searchable(text: $search, prompt: "Name, user name, site or tag").textInputAutocapitalization(.never).autocorrectionDisabled()
            .onChange(of: search) { model.touched() }
    }
}

private struct CodeLine: View {
    let model: VaultModel
    let item: Item
    @State private var code: VaultModel.Code?

    var body: some View {
        Button { Task { await model.copyCode(item) } } label: {
            HStack(spacing: 14) {
                ItemBadge(item: item)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name).lineLimit(1).foregroundStyle(Color.primary)
                    if !item.username.isBlank { Text(verbatim: item.username.visible).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 8)
                if let code { CodeText(code: code) }
            }
        }
        .task(id: item.revision) { await model.follow(item) { code = $0 } }
    }
}

/// The digits, and for how long they still work.
struct CodeText: View {
    let code: VaultModel.Code

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { t in
            let left = max(0, Int(code.until.timeIntervalSince(t.date).rounded(.up)))
            HStack(spacing: 10) {
                Text(verbatim: code.text.spaced).font(.title3.monospacedDigit()).foregroundStyle(Color.primary).accessibilityLabel(Text(verbatim: code.text))
                Text(verbatim: String(left)).font(.subheadline.monospacedDigit()).foregroundStyle(left <= 5 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
        }
    }
}
private extension String {
    var spaced: String { count == 6 ? prefix(3) + " " + suffix(3) : self }
}
