import CryptoKit
import Foundation

/// What opens the search from any app. The usual one is not that of 1Password, because both may be there.
public enum QuickKey: Int, CaseIterable, Sendable {
    case off, own, like1Password
    /// As it is written in a menu.
    public var keys: String { switch self { case .off: ""; case .own: "⇧⌥Space"; case .like1Password: "⇧⌘Space" } }
}

/// What the owner may choose about locking. The agent keeps it, and no choice makes it lock later than
/// without one.
public struct Rules: Equatable, Sendable {
    public static let longest = 10
    public var idleMinutes = Rules.longest
    /// Whether Touch ID may open the vault, once the password has.
    public var touch = true
    public var menuBar = true
    public var quick = QuickKey.own
    /// Whether Gluon's own window asks each time before it shows or copies something of the open vault. Not
    /// in `stored`: any program could then turn it off.
    public var asks = true
    /// The vaults whose items are filled in nowhere by themselves. The agent keeps them, so they are not in `values`.
    package var quiet = Quiet()

    public init() {}

    /// Whether something needs the owner's yes before it changes to `new`.
    package func isLooser(in new: Rules) -> Bool { new.idleMinutes > idleMinutes || new.touch && !touch || asks && !new.asks }

    package var values: [Value] { [.number(UInt64(idleMinutes)), .flag(touch), .flag(menuBar), .number(UInt64(quick.rawValue)), .flag(asks)] }
    package init(minutes: UInt64, touch: Bool, menuBar: Bool, quick: UInt64, asks: Bool = true) throws {
        guard let m = Int(exactly: minutes), 1...Self.longest ~= m, let q = Int(exactly: quick).flatMap(QuickKey.init) else { throw Failure.badRequest }
        (idleMinutes, self.touch, self.menuBar, self.quick, self.asks) = (m, touch, menuBar, q, asks)
    }

    /// As kept on the disk, where any program of the owner's can change it. What makes no sense is ignored.
    package init(stored: [String: Any]) {
        if let m = stored["idleMinutes"] as? Int, 1...Self.longest ~= m { idleMinutes = m }
        if let t = stored["touch"] as? Bool { touch = t }
        if let b = stored["menuBar"] as? Bool { menuBar = b }
        if let q = (stored["quick"] as? Int).flatMap(QuickKey.init) { quick = q }
        quiet = Quiet(stored: stored["quietSpaces"] as? [Data] ?? [])
    }
    package var stored: [String: Any] {
        var all: [String: Any] = ["idleMinutes": idleMinutes, "touch": touch, "menuBar": menuBar, "quick": quick.rawValue]
        if !quiet.isEmpty { all["quietSpaces"] = quiet.stored }
        return all
    }
}

/// Vaults that the items are sorted into, by a digest of what an item says of them: what stands in the vault is not written down beside it. It is no
/// secret to whoever guesses a name.
package struct Quiet: Equatable, Sendable {
    private var salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    private var all: Set<Data> = []

    package init() {}
    /// The salt first. What makes no sense is ignored.
    package init(stored: [Data]) {
        guard let first = stored.first, first.count == salt.count else { return }
        (salt, all) = (first, Set(stored.dropFirst().filter { $0.count == SHA256.byteCount }))
    }
    package var stored: [Data] { [salt] + all.sorted { $0.lexicographicallyPrecedes($1) } }
    package var isEmpty: Bool { all.isEmpty }
    package func contains(_ space: String) -> Bool { !space.isEmpty && all.contains(digest(space)) }
    package mutating func set(_ space: String, _ on: Bool) { if on { all.insert(digest(space)) } else { all.remove(digest(space)) } }
    private func digest(_ space: String) -> Data { Data(SHA256.hash(data: salt + Data(space.utf8))) }
    /// Without any, the salt says nothing.
    package static func == (a: Quiet, b: Quiet) -> Bool { a.all == b.all && (a.all.isEmpty || a.salt == b.salt) }
}

/// The phone that may say yes to `vlt read`.
public struct PhoneState: Equatable, Sendable {
    /// This build has the way to a phone.
    public let possible: Bool
    public let name: String?
    /// Also while the vault is locked. Only after it was opened with the password once.
    public let opens: Bool
}

/// Given to the app when it is started for its settings. Opens a window and nothing else.
public let settingsArgument = "--settings"
/// Given to the app when it is started for the search alone.
public let quickArgument = "--quick"
