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
        /// Came in with the Secret Key, so no other device was asked.
        public let byKey: Bool
        package init(id: Data, manages: Bool, isThis: Bool, byKey: Bool = false) { (self.id, self.manages, self.isThis, self.byKey) = (id, manages, isThis, byKey) }
        /// Short enough to compare by eye. Tells devices apart, and proves nothing.
        public var number: String { id.prefix(4).map { String(format: "%02X", $0) }.joined() }
    }

    /// What becomes of a new device that has only the Secret Key and the password.
    public enum Key: UInt64, Sendable {
        case none = 0
        /// Not on the server yet, so it opens nothing.
        case waiting
        case ready
        /// Another device made it, and only that one can show it.
        case elsewhere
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
    /// Items of other people that were changed here, although their owners let this one only read them.
    public let kept: [Data]
    /// Why something that is shared with other people did not arrive or could not be sent.
    public let sharing: Failure?
    public let key: Key
    /// How much of its room on the server is used, in percent.
    public let used: Int
    public var isNearlyFull: Bool { used >= 80 }

    package init(
        possible: Bool, situation: Situation = .off, devices: [Device] = [], trouble: Failure? = nil, conflicts: [Data] = [], left: Int = 0, last: Date? = nil,
        kept: [Data] = [], sharing: Failure? = nil, key: Key = .none, used: Int = 0
    ) {
        (self.possible, self.situation, self.devices, self.trouble) = (possible, situation, devices, trouble)
        (self.conflicts, self.left, self.last, self.kept, self.sharing, self.key) = (conflicts, left, last, kept, sharing, key)
        self.used = used
    }
    init(_ p: inout Parts) throws {
        possible = try p.flag()
        guard let s = Situation(rawValue: try p.number()) else { throw BadMessage() }
        situation = s
        devices = try p.each(parts: 4) { Device(id: try $0.bytes(), manages: try $0.flag(), isThis: try $0.flag(), byKey: try $0.flag()) }
        trouble = Failure(number: try p.number())
        conflicts = try p.ids()
        left = try p.count()
        var l = try Parts(try p.next())
        last = l.isEmpty ? nil : Date(timeIntervalSince1970: TimeInterval(try l.number()))
        kept = try p.ids()
        sharing = Failure(number: try p.number())
        guard let k = Key(rawValue: try p.number()) else { throw BadMessage() }
        key = k
        used = try p.count()
    }
    package var value: Value {
        .list([
            .flag(possible), .number(situation.rawValue), .list(devices.map { .list([.bytes($0.id), .flag($0.manages), .flag($0.isThis), .flag($0.byKey)]) }),
            .number(UInt64(trouble?.rawValue ?? 0)), .list(conflicts.map(Value.bytes)), .number(UInt64(left)),
            .maybe(last.map { .number(UInt64(max(0, $0.timeIntervalSince1970))) }), .list(kept.map(Value.bytes)), .number(UInt64(sharing?.rawValue ?? 0)), .number(key.rawValue), .number(UInt64(used)),
        ])
    }
}

extension Failure {
    /// 0 is none.
    package init?(number: UInt64) {
        if number == 0 { return nil }
        self = Failure(rawValue: Int32(clamping: number)) ?? .badRequest
    }
}

/// The people whom the owner knows, and which items and vaults go to them and came from them.
public struct Sharing: Equatable, Sendable {
    public enum Role: UInt64, Sendable {
        /// Being taken back, or not here yet.
        case none = 0
        case reads, changes
    }
    public struct Person: Equatable, Sendable, Identifiable {
        public let id: Data
        /// As the owner of this vault calls them.
        public let name: String
        /// They have confirmed it too, so something can be shared.
        public let isIn: Bool
        package init(id: Data, name: String, isIn: Bool) { (self.id, self.name, self.isIn) = (id, name, isIn) }
    }
    public struct Share: Equatable, Hashable, Sendable {
        public let item: Data
        public let person: Data
        public let role: Role
        /// Programs of the one who gets it may use it too, if they allow that there.
        public let programs: Bool
        package init(item: Data, person: Data, role: Role, programs: Bool = false) { (self.item, self.person, self.role, self.programs) = (item, person, role, programs) }
    }
    /// A vault with all that is in it, also what comes into it later.
    public struct Whole: Equatable, Hashable, Sendable {
        /// As in `Space.id`.
        public let space: String
        public let person: Data
        public let role: Role
        public let programs: Bool
        package init(space: String, person: Data, role: Role, programs: Bool = false) { (self.space, self.person, self.role, self.programs) = (space, person, role, programs) }
    }
    package static func number(_ role: Role, programs: Bool) -> UInt64 { role.rawValue + (programs && role != .none ? 4 : 0) }
    package static func read(_ number: UInt64) -> (role: Role, programs: Bool)? {
        guard let role = Role(rawValue: number & ~4) else { return nil }
        return role == .none && number > 0 ? nil : (role, number > 4)
    }
    /// The vault takes no more during the trial.
    public static let mostPeople = 8
    /// To each person.
    public static let mostItems = 10
    public static let mostSpaces = 10

    public let people: [Person]
    public let given: [Share]
    public let received: [Share]
    /// Came from others, also earlier, and no program here may use them.
    public let barred: Set<Data>
    public let givenSpaces: [Whole]
    public let receivedSpaces: [Whole]

    package init(people: [Person] = [], given: [Share] = [], received: [Share] = [], barred: Set<Data> = [], givenSpaces: [Whole] = [], receivedSpaces: [Whole] = []) {
        (self.people, self.given, self.received, self.barred, self.givenSpaces, self.receivedSpaces) = (people, given, received, barred, givenSpaces, receivedSpaces)
    }
    /// From the replies to `shareState` and `shareVaults`.
    package init(_ p: inout Parts, spaces: inout Parts) throws {
        people = try p.each(parts: 3) { Person(id: try $0.bytes(), name: try $0.text(), isIn: try $0.number() > 0) }
        func shares(_ p: inout Parts) throws -> [Share] {
            try p.each(parts: 3) {
                let (item, person, number) = (try $0.bytes(), try $0.bytes(), try $0.number())
                guard let (role, programs) = Self.read(number) else { throw BadMessage() }
                return Share(item: item, person: person, role: role, programs: programs)
            }
        }
        (given, received) = (try shares(&p), try shares(&p))
        barred = Set(try p.ids())
        func wholes(_ p: inout Parts) throws -> [Whole] {
            try p.each(parts: 3) {
                let (space, person, number) = (try $0.text(), try $0.bytes(), try $0.number())
                guard let (role, programs) = Self.read(number) else { throw BadMessage() }
                return Whole(space: space, person: person, role: role, programs: programs)
            }
        }
        (givenSpaces, receivedSpaces) = (try wholes(&spaces), try wholes(&spaces))
    }

    public func person(_ id: Data) -> Person? { people.first { $0.id == id } }
    /// Who gets this item.
    public func given(_ item: Data) -> [Share] { given.filter { $0.item == item } }
    /// Whose item it is, if it is not the owner's own.
    public func received(_ item: Data) -> Share? { received.first { $0.item == item } }
    /// Can be forgotten without anything being shared any longer.
    public func hasNothing(with p: Person) -> Bool { !(given + received).contains { $0.person == p.id } && !(givenSpaces + receivedSpaces).contains { $0.person == p.id } }

    public func given(_ space: Space) -> [Whole] { givenSpaces.filter { $0.space == space.id } }
    /// Whose vault it is. Nil for an own one, and for one that is no longer shared.
    public func received(_ space: Space) -> Whole? { receivedSpaces.first { $0.space == space.id } }
    /// Who has confirmed, and can take one more.
    public func possible(for space: Space) -> [Person] {
        people.filter { p in p.isIn && (given(space).contains { $0.person == p.id } || givenSpaces.count { $0.person == p.id } < Self.mostSpaces) }
    }
    /// Whether the owner can put something into it.
    public func takes(_ space: Space) -> Bool { !space.isTheirs || received(space)?.role == .changes }
    /// Not what is in a vault that its owner lets others only read. How it is kept can still be changed.
    public func mayChange(_ item: Item) -> Bool { received(Space(id: item.shelf.space)).map { $0.role == .changes } ?? true }
    /// Where the item can go. What is in a vault of someone else stays there, and what came by itself is not passed on.
    public func places(for item: Item, among all: [Space]) -> [Space] {
        if Space(id: item.shelf.space).isTheirs { return [] }
        return all.filter { !$0.isTheirs || takes($0) && received(item.id) == nil }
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
        /// Favorite, tags, archive and earlier passwords.
        public static let shelf = Self(rawValue: 1024)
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
    /// The vault tells the two kinds of codes apart as well. This is for the owner to see which it is.
    package enum Kind: String { case device = "gluon-sync:1:", person = "gluon-share:1:" }
    package static func text(_ code: Data, _ kind: Kind = .device) -> String { kind.rawValue + code.base64EncodedString() }
    /// What a phone reads at once: also the code that lets it answer the Mac's questions, and what tells whether the
    /// Mac's password was typed there. Neither is in the code that is copied.
    package static func all(_ code: String, phone: String?, hint: Data?) -> String {
        ([code] + [phone, hint.map { same + $0.base64EncodedString() }].compactMap { $0 }).joined(separator: " ")
    }
    private static let same = "gluon-same:1:"
    /// Nil if the Mac gave none, or this app is too old for it.
    package static func hint(_ text: String) -> Data? {
        text.split(whereSeparator: \.isWhitespace).dropFirst().first { $0.hasPrefix(same) }.flatMap { Data(base64Encoded: String($0.dropFirst(same.count))) }
    }
    /// Forgives what copying adds around it, and leaves the phone's part alone.
    package static func read(_ text: String, _ kind: Kind = .device) -> Data? {
        let (t, start) = (text.split(whereSeparator: \.isWhitespace).first ?? "", kind.rawValue)
        guard t.hasPrefix(start), t.utf8.count < 512 else { return nil }
        return Data(base64Encoded: String(t.dropFirst(start.count)))
    }
}
