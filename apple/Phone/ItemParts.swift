import GluonCore
import SwiftUI

/// Tells items apart at a glance. Drawn here: fetching the picture of a site would tell others what the owner has.
struct ItemBadge: View {
    let item: Item
    var size = 36.0

    /// Where there is no letter or digit in a name, the picture of its kind.
    static func letter(_ item: Item) -> String? {
        guard !item.damaged, item.kind == .login, let c = item.name.first(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return String(c).uppercased()
    }
    /// The same for the same name each time, unlike Swift's own hash.
    static func hue(_ name: String) -> Double {
        Double(name.lowercased().unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value } % 12) / 12
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        Group {
            if let letter = Self.letter(item) {
                Text(verbatim: letter).font(.system(size: size * 0.5, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                    .frame(width: size, height: size).background(Color(hue: Self.hue(item.name), saturation: 0.6, brightness: 0.5), in: shape)
            } else {
                Image(systemName: item.picture).font(.system(size: size * 0.45)).foregroundStyle(Color.mark)
                    .frame(width: size, height: size).background(Color.mark.opacity(0.12), in: shape)
            }
        }
        .accessibilityHidden(true)
    }
}

/// What is done most often with an item, without opening it.
struct ItemActions: View {
    let model: VaultModel
    let item: Item
    @Environment(\.openURL) private var openURL

    var body: some View {
        if !item.damaged {
            Section {
                if !item.username.isEmpty { Button(String(localized: "Copy: \(item.kind.usernameName)"), systemImage: "person") { model.put(item.username) } }
                if item.hasSecret { Button(String(localized: "Copy: \(item.name(of: .secret))"), systemImage: "key") { Task { await model.copy(item, .secret) } } }
                if item.hasCode { Button("Copy the one-time code", systemImage: "clock") { Task { await model.copyCode(item) } } }
                if let link = item.sites.lazy.compactMap(\.link).first { Button("Open the site", systemImage: "safari") { openURL(link) } }
            }
            if model.canEdit, item.shelf.trashed == nil {
                Section {
                    Button(item.shelf.favorite ? "Remove from favorites" : "Add to favorites", systemImage: item.shelf.favorite ? "star.slash" : "star") { Task { await model.arrange(item) { $0.favorite.toggle() } } }
                    if model.canChange(item) { Button("Edit", systemImage: "pencil") { model.edit(item) } }
                }
            }
        }
    }
}
