import Foundation

// How the owner keeps the items. Also on the phone.

/// Which items the list shows.
public enum Filter: Hashable, Sendable {
    case all, favorites, attention, codes, archive, trash
    case kind(Kind)
    case tag(String), space(Space)

    public var name: String {
        switch self {
        case .all: L("All Items")
        case .favorites: L("Favorites")
        case .attention: L("Needs Attention")
        case .codes: L("Could Use One-Time Codes")
        case .archive: L("Archive")
        case .trash: L("Trash")
        case .kind(let k): k.name
        case .tag(let t): t.visible
        case .space(let s): s.name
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
    func lists(_ i: Item, lacksCode: (Item) -> Bool, needsAttention: (Item) -> Bool) -> Bool {
        // In the trash it is nowhere else, whatever else is said of it.
        if self == .trash || i.shelf.trashed != nil { return self == .trash && i.shelf.trashed != nil }
        if self == .archive || i.shelf.archived { return self == .archive && i.shelf.archived }
        return switch self {
        case .all, .archive, .trash: true
        case .favorites: i.shelf.favorite
        case .attention: needsAttention(i)
        case .codes: lacksCode(i)
        case .kind(let k): i.kind == k && !i.damaged
        case .tag(let t): i.shelf.tags.contains(t)
        case .space(let s): i.shelf.space == s.id
        }
    }
}

public extension [Item] {
    /// Those in use, in the order of the alphabet.
    var tags: [String] {
        Set(filter { !$0.shelf.isAway }.flatMap(\.shelf.tags)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// In which order the list shows them.
public enum Order: String, CaseIterable, Identifiable, Sendable {
    case name, created, changed
    public var id: Self { self }
    public var name: String {
        switch self {
        case .name: L("Name")
        case .created: L("Date Added")
        case .changed: L("Date Changed")
        }
    }
    /// The latest first. Those without a date are last, and those that cannot be read after everything.
    public func sorted(_ items: [Item]) -> [Item] {
        func date(_ i: Item) -> Date {
            switch self {
            case .name: .distantPast
            case .created: i.shelf.created ?? .distantPast
            case .changed: i.shelf.changed ?? .distantPast
            }
        }
        return items.sorted {
            if $0.damaged != $1.damaged { return $1.damaged }
            let (a, b) = (date($0), date($1))
            if a != b { return a > b }
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id.lexicographicallyPrecedes($1.id) : order == .orderedAscending
        }
    }
}

public extension Item {
    /// What could be better about its password and its sites, and what to do.
    func advice(_ review: Review?) -> [String] {
        guard !shelf.isAway else { return [] }
        let r = review ?? Review()
        return (r.isLeaked ? [L("This password is in a known leak, so anybody can try it. Make a new one at the site, and save it here.")] : [])
            + (r.isWeak ? [L("This password is easy to guess. Make a new one at the site, and save it here.")] : [])
            + (r.others > 0 ? [L("The same password is in \(r.others) other items. If one site leaks it, the others are open too.")] : [])
            + (openSite == nil ? [] : [L("The saved site is not encrypted (http). If the site has an https address, save that one.")])
    }
    /// What the owner could do, although nothing is wrong.
    func offer(_ review: Review?) -> String? {
        !shelf.isAway && review?.lacksCode == true ? L("This site also takes one-time codes. Turn on two-step sign-in there, and save the setup key here.") : nil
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
    public var isUsable: Bool { Shelf.takes(typed) }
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

/// One of the vaults that the owner sorts the items into, which is what the apps call it. On disk, and for the keys,
/// they are all in one.
public struct Space: Identifiable, Hashable, Sendable {
    /// Stays the same when it gets another name. Empty is the one that everybody has.
    public let id: String
    private let given: String

    public init(id: String = "", name: String = "") { (self.id, given) = (id, name) }

    public var isFirst: Bool { id.isEmpty }
    /// It came from someone else, who may have ended that since.
    public var isTheirs: Bool { id.hasPrefix("@") && id.utf8.count == 33 }
    public var name: String { given.isEmpty ? (isFirst ? L("Personal") : L("Vault Without a Name")) : given.visible }
}

/// What the owner types as the name of a vault.
public struct SpaceName: Equatable, Sendable {
    /// Nil for a new one.
    public let space: Space?
    private let others: [Space]
    public var new: String

    public init(_ space: Space?, among all: [Space]) { (self.space, others, new) = (space, all.filter { $0.id != space?.id && !$0.isTheirs }, space?.name ?? "") }

    public var result: String { new.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var isTyping: Bool { !result.isEmpty }
    public var isTaken: Bool { others.contains { $0.name == result } }
    public var isTooLong: Bool { isTyping && !Shelf.takes(result) }
    public var isReady: Bool { isTyping && !isTaken && !isTooLong }
}

/// Where an item goes while the owner chooses a vault for it.
public struct SpaceDraft: Equatable, Sendable {
    public let all: [Space]
    public var chosen: String
    /// Typing a name wins over what is chosen.
    public var new = ""

    public init(_ item: Item, among spaces: [Space]) { (chosen, all) = (item.shelf.space, spaces) }

    public var typed: String { new.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var isTyping: Bool { !typed.isEmpty }
    public var isReady: Bool { !isTyping || Shelf.takes(typed) }
    /// Nil if it has to be made first. One that is there already is taken by its name.
    public var result: String? { isTyping ? all.first { $0.name == typed }?.id : chosen }
}

extension Shelf {
    /// What the vault takes as the name of a tag or a vault: no line break or the like, and not too long.
    package static func takes(_ name: String) -> Bool { !name.isBlank && name.visible == name && name.unicodeScalars.count <= longestTag }
}
