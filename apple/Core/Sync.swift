import Foundation

/// How this vault stands with the other devices of its owner.
public struct SyncState: Equatable, Sendable {
    public enum Situation: UInt64, Sendable {
        case off = 0, on
        /// Joined, but the other device has not let it in yet, or that has not arrived.
        case waiting
        /// The keys of the vault were replaced. It has to be added again as a new device.
        case outdated
    }
    public struct Device: Equatable, Sendable, Identifiable {
        public let id: Data
        /// May also add and remove devices.
        public let manages: Bool
        public let isThis: Bool
        package init(id: Data, manages: Bool, isThis: Bool) { (self.id, self.manages, self.isThis) = (id, manages, isThis) }
        /// Short enough to compare by eye. Tells devices apart, and proves nothing.
        public var number: String { id.prefix(4).map { String(format: "%02X", $0) }.joined() }
    }

    /// This build knows a sync server.
    public let possible: Bool
    public let situation: Situation
    public let devices: [Device]
    /// Why the last attempt did not end well.
    public let trouble: Failure?
    /// Items that were changed on several devices. The owner has to choose.
    public let conflicts: [Data]
    /// Items that did not arrive or could not be sent, because they are damaged or made by a later version.
    public let left: Int
    /// The last time that everything was exchanged.
    public let last: Date?

    package init(possible: Bool, situation: Situation = .off, devices: [Device] = [], trouble: Failure? = nil, conflicts: [Data] = [], left: Int = 0, last: Date? = nil) {
        (self.possible, self.situation, self.devices, self.trouble) = (possible, situation, devices, trouble)
        (self.conflicts, self.left, self.last) = (conflicts, left, last)
    }
    init(_ p: inout Parts) throws {
        possible = try p.flag()
        guard let s = Situation(rawValue: try p.number()) else { throw BadMessage() }
        situation = s
        devices = try p.each(parts: 3) { Device(id: try $0.bytes(), manages: try $0.flag(), isThis: try $0.flag()) }
        let code = try p.number()
        trouble = code == 0 ? nil : Failure(rawValue: Int32(clamping: code)) ?? .badRequest
        conflicts = try p.ids()
        left = try p.count()
        var l = try Parts(try p.next())
        last = l.isEmpty ? nil : Date(timeIntervalSince1970: TimeInterval(try l.number()))
    }
    package var value: Value {
        .list([
            .flag(possible), .number(situation.rawValue), .list(devices.map { .list([.bytes($0.id), .flag($0.manages), .flag($0.isThis)]) }),
            .number(UInt64(trouble?.rawValue ?? 0)), .list(conflicts.map(Value.bytes)), .number(UInt64(left)),
            .maybe(last.map { .number(UInt64(max(0, $0.timeIntervalSince1970))) }),
        ])
    }
}

/// One of several versions of an item. Tells what is different without showing any secret.
public struct SyncChoice: Equatable, Sendable, Identifiable {
    public struct Version: Hashable, Sendable {
        let commit: Data
        let index: UInt64
        var value: Value { .list([.bytes(commit), .number(index)]) }
    }
    public enum State: UInt64, Sendable { case deleted = 0, readable, unreadable }
    /// Parts that are not as in the vault.
    public struct Differences: OptionSet, Sendable {
        public let rawValue: UInt64
        public init(rawValue: UInt64) { self.rawValue = rawValue }
        public static let title = Self(rawValue: 1), username = Self(rawValue: 2), secret = Self(rawValue: 4), code = Self(rawValue: 8)
        public static let sites = Self(rawValue: 16), notes = Self(rawValue: 32), fields = Self(rawValue: 64), passkeys = Self(rawValue: 128)
        public static let kind = Self(rawValue: 256), notHere = Self(rawValue: 512)
    }
    public let id: Version
    /// The device that wrote it.
    public let device: Data
    public let state: State
    public let title: String, username: String, site: String
    public let differences: Differences

    init(_ p: inout Parts) throws {
        var v = try Parts(try p.next(), 2)
        id = Version(commit: try v.bytes(), index: try v.number())
        device = try p.bytes()
        guard let s = State(rawValue: try p.number()) else { throw BadMessage() }
        state = s
        (title, username, site) = (try p.text(), try p.text(), try p.text())
        differences = Differences(rawValue: try p.number())
    }
}

/// What one device shows and another reads. Whoever has it can try to join, but the six digits tell.
package enum SyncCode {
    private static let start = "gluon-sync:1:"
    package static func text(_ code: Data) -> String { start + code.base64EncodedString() }
    /// Forgives what copying adds around it.
    package static func read(_ text: String) -> Data? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix(start), t.utf8.count < 512 else { return nil }
        return Data(base64Encoded: String(t.dropFirst(start.count)))
    }
}
