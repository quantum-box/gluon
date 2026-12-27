import Foundation

/// What the owner may choose about locking. The agent keeps it, and no choice makes it lock later than
/// without one.
public struct Rules: Equatable, Sendable {
    public static let longest = 10
    public var idleMinutes = Rules.longest
    /// Whether Touch ID may open the vault, once the password has.
    public var touch = true
    public var menuBar = true

    public init() {}

    /// Whether something needs the owner's yes before it changes to `new`.
    package func isLooser(in new: Rules) -> Bool { new.idleMinutes > idleMinutes || new.touch && !touch }

    package var values: [Value] { [.number(UInt64(idleMinutes)), .flag(touch), .flag(menuBar)] }
    package init(minutes: UInt64, touch: Bool, menuBar: Bool) throws {
        guard let m = Int(exactly: minutes), 1...Self.longest ~= m else { throw Failure.badRequest }
        (idleMinutes, self.touch, self.menuBar) = (m, touch, menuBar)
    }

    /// As kept on the disk, where any program of the owner's can change it. What makes no sense is ignored.
    package init(stored: [String: Any]) {
        if let m = stored["idleMinutes"] as? Int, 1...Self.longest ~= m { idleMinutes = m }
        if let t = stored["touch"] as? Bool { touch = t }
        if let b = stored["menuBar"] as? Bool { menuBar = b }
    }
    package var stored: [String: Any] { ["idleMinutes": idleMinutes, "touch": touch, "menuBar": menuBar] }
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
