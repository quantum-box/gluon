import Foundation

// How the owner keeps the items. Also on the phone.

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

public extension Filter {
    /// `needsAttention` is asked only where it matters.
    func lists(_ i: Item, needsAttention: (Item) -> Bool) -> Bool {
        if self == .archive { return i.shelf.archived }
        guard !i.shelf.archived else { return false }
        return switch self {
        case .all, .archive: true
        case .favorites: i.shelf.favorite
        case .attention: needsAttention(i)
        case .kind(let k): i.kind == k && !i.damaged
        case .tag(let t): i.shelf.tags.contains(t)
        }
    }
}

public extension [Item] {
    /// Those in use, in the order of the alphabet.
    var tags: [String] {
        Set(filter { !$0.shelf.archived }.flatMap(\.shelf.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

public extension Item {
    /// What could be better about its password and its sites, and what to do.
    func advice(_ review: Review?) -> [String] {
        guard !shelf.archived else { return [] }
        let r = review ?? Review()
        return (r.isWeak ? [L("This password is easy to guess. Make a new one at the site, and save it here.")] : [])
            + (r.others > 0 ? [L("The same password is in \(r.others) other items. If one site leaks it, the others are open too.")] : [])
            + (openSite == nil ? [] : [L("The saved site is not encrypted (http). If the site has an https address, save that one.")])
    }
}

/// The tags of one item while the owner chooses them.
public struct TagDraft: Equatable, Sendable {
    /// Those in use, and those that were made here.
    public private(set) var all: [String]
    public private(set) var chosen: [String]
    public var new = ""

    public init(_ item: Item, among tags: [String]) { (chosen, all) = (item.shelf.tags, tags + item.shelf.tags.filter { !tags.contains($0) }) }

    private var typed: String { new.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var isTyping: Bool { !typed.isEmpty }
    /// What the vault takes: no line break or the like, and not too long.
    public var isUsable: Bool { !typed.isBlank && typed.visible == typed && typed.unicodeScalars.count <= Shelf.longestTag }
    /// With the one that was typed and not added yet.
    public var result: [String] { isUsable && !chosen.contains(typed) ? chosen + [typed] : chosen }
    public var isReady: Bool { (!isTyping || isUsable) && result.count <= Shelf.mostTags }

    public mutating func choose(_ tag: String, _ on: Bool) { chosen = chosen.filter { $0 != tag } + (on ? [tag] : []) }
    public mutating func add() {
        guard isUsable else { return }
        if !all.contains(typed) { all.append(typed) }
        (chosen, new) = (result, "")
    }
}
