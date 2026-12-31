import Foundation

/// Which items the list shows.
public enum Filter: Hashable, Sendable {
    case all, favorites, attention, archive
    case kind(Kind)
    case tag(String)

    public var name: String {
        switch self {
        case .all: L("All Items")
        case .favorites: L("Favorites")
        case .attention: L("Needs Attention")
        case .archive: L("Archive")
        case .kind(let k): k.name
        case .tag(let t): t.visible
        }
    }
}

public extension Item {
    /// A page of its own that sends what is typed without encryption. This Mac itself is no such thing.
    var openSite: Site? {
        guard kind == .login, hasSecret else { return nil }
        return sites.first { s in
            guard let host = s.link?.host()?.lowercased(), !s.isEncrypted else { return false }
            return host != "localhost" && !host.hasSuffix(".localhost") && host != "127.0.0.1" && host != "::1"
        }
    }
}

extension AppModel {
    public func needsAttention(_ i: Item) -> Bool { !i.shelf.archived && (reviews[i.id] != nil || i.openSite != nil || i.rules.contains { $0.isEnding() }) }

    func isListed(_ i: Item) -> Bool {
        if filter == .archive { return i.shelf.archived }
        guard !i.shelf.archived else { return false }
        return switch filter {
        case .all, .archive: true
        case .favorites: i.shelf.favorite
        case .attention: needsAttention(i)
        case .kind(let k): i.kind == k && !i.damaged
        case .tag(let t): i.shelf.tags.contains(t)
        }
    }

    /// Those in use, in the order of the alphabet.
    public var tags: [String] {
        Set(items.filter { !$0.shelf.archived }.flatMap(\.shelf.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Changes nothing that anybody else sees or that the item holds, so nothing is asked.
    public func arrangeAsked(_ item: Item, said: String? = nil, _ change: (inout Shelf) -> Void) async {
        var new = item.shelf
        change(&new)
        guard new != item.shelf else { return }
        let done = await asking.quietly { [self] in try await arrange(item, new) }
        if done, let said { asking.say(said) }
    }
    public func archiveAsked(_ item: Item) async {
        let away = !item.shelf.archived
        await arrangeAsked(item, said: away ? L("“\(item.shortName)” is in the archive now. It is no longer filled in anywhere") : L("“\(item.shortName)” is back among your items")) { $0.archived = away }
    }
    public func forgetEarlierAsked(_ item: Item) async {
        await asking(refused: L("Canceled. Nothing was changed")) { [self] in
            try await arrange(item, item.shelf, forgetting: true)
            return L("The earlier passwords were deleted")
        }
    }
}
