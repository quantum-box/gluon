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
    }
    package var stored: [String: Any] { ["idleMinutes": idleMinutes, "touch": touch, "menuBar": menuBar, "quick": quick.rawValue] }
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
