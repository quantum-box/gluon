import Foundation

/// Carries one message to the vault, and a file the owner chose if the message is about one.
public protocol VaultTransport: Sendable {
    func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply
    func onNews(_ act: @escaping @Sendable (AgentNews) -> Void)
}

public enum AgentNews: Sendable {
    /// The session, or 0 if there was none yet.
    case ended(UInt64)
    /// By another program.
    case opened
    /// Another program saved something in the open vault.
    case changed
    /// The owner chose the settings in the menu bar.
    case settings
    /// The owner wants the search, from whatever app they are in.
    case quick
    /// The way to the vault is gone.
    case lost
}

public struct VaultReply: Sendable {
    package let value: Value
    package init(value: Value) { self.value = value }
}

/// The owner's passkey for Gluon itself. It is kept outside Gluon, because one inside could not be used while locked.
public struct OwnPasskey: Equatable, Sendable {
    /// Which passkey, and what it has to answer to.
    public struct Ask: Equatable, Sendable {
        public let passkey: Data
        public let salt: Data
        public init(passkey: Data, salt: Data) { (self.passkey, self.salt) = (passkey, salt) }
    }
    /// Nil if this build cannot have one.
    public let domain: String?
    /// Nil if none opens this vault.
    public let asks: Ask?
    public init(domain: String? = nil, asks: Ask? = nil) { (self.domain, self.asks) = (domain, asks) }
}

/// Calls may take most of a second, or as long as a prompt is shown, and must not run on the main thread.
public struct VaultClient: Sendable {
    let transport: any VaultTransport

    /// Valid until the next lock.
    public struct Session: Equatable, Sendable {
        package let number: UInt64
        package init(number: UInt64) { self.number = number }
    }

    public struct Look: Sendable {
        public let situation: Situation
        public let touchID: Bool
        /// Set if the agent still has the vault open, as after quitting the app.
        public let open: Session?
        /// A change of keys that ended while perhaps nobody listened.
        package let change: (op: Op, result: Result<Bool, any Error>)?
    }

    package init(_ transport: any VaultTransport) { self.transport = transport }

    public func look(again: Bool) throws -> Look {
        var p = try Parts(try call(AgentOp.look.rawValue, [.flag(again)]), 4)
        guard let situation = Situation(rawValue: try p.number()) else { throw BadMessage() }
        let touchID = try p.flag()
        var open = try Parts(try p.next())
        let session = open.isEmpty ? nil : Session(number: try open.number())
        let change = try p.each(parts: 3) { c in
            guard let op = Op(rawValue: UInt32(clamping: try c.number())) else { throw BadMessage() }
            let (code, finished) = (Int32(clamping: try c.number()), try c.flag())
            return (op: op, result: code == 0 ? .success(finished) : .failure(Failure(rawValue: code) ?? .badRequest) as Result<Bool, any Error>)
        }
        return Look(situation: situation, touchID: touchID, open: session, change: change.first)
    }

    private func call(_ op: UInt32, _ arguments: [Value], _ file: FileHandle? = nil) throws -> Value {
        let request = Value.list(arguments)
        var bytes = [UInt8]()
        bytes.reserveCapacity(request.room)
        request.write(to: &bytes)
        return try transport.send(op, bytes, file).value
    }
    private func call(_ op: Op, _ arguments: [Value] = [], _ parts: Int? = 0, _ file: FileHandle? = nil) throws -> Parts {
        try Parts(try call(op.rawValue, arguments, file), parts)
    }
    private func call(_ op: Op, _ s: Session, _ arguments: [Value] = [], _ parts: Int? = 0, _ file: FileHandle? = nil) throws -> Parts {
        try call(op, [.number(s.number)] + arguments, parts, file)
    }

    public func lock() throws { _ = try call(.lock) }
    /// `startingOver` sets a locked vault aside. It stays on disk.
    public func create(password: String, startingOver: Bool = false) throws {
        _ = try call(.create, [.text(password), .flag(startingOver)])
    }

    public func unlock(_ c: Credential) throws -> Session {
        var p = try call(.unlock, c.values, 2)
        return Session(number: try p.number())
    }
    /// With the password that a new vault was just made with. It was typed once, so this does not set up Touch ID,
    /// which would hide a slip for two weeks.
    func unlockNew(_ password: String) throws -> Session {
        var p = try call(.unlock, [.number(3), .text(password)], 2)
        return Session(number: try p.number())
    }
    public func unlockByTouch() throws -> Session {
        var p = try Parts(try call(AgentOp.unlockByTouch.rawValue, []), 2)
        return Session(number: try p.number())
    }

    public func ownPasskey() throws -> OwnPasskey {
        var p = try Parts(try call(AgentOp.ownPasskey.rawValue, []), 2)
        return OwnPasskey(domain: try p.texts().first, asks: try p.each(parts: 2) { OwnPasskey.Ask(passkey: try $0.bytes(), salt: try $0.bytes()) }.first)
    }
    /// What to ask the new passkey for.
    func newOwnPasskey(_ s: Session, password: String) throws -> Data {
        var p = try Parts(try call(AgentOp.ownPasskeyNew.rawValue, [.number(s.number), .text(password)]), 1)
        return try p.bytes()
    }
    func keepOwnPasskey(_ s: Session, _ passkey: Data, secret: Data) throws {
        _ = try Parts(try call(AgentOp.ownPasskeyKeep.rawValue, [.number(s.number), .bytes(passkey), .bytes(secret)]), 0)
    }
    func unlockByPasskey(_ secret: Data) throws -> Session {
        var p = try Parts(try call(AgentOp.unlockByPasskey.rawValue, [.bytes(secret)]), 2)
        return Session(number: try p.number())
    }
    func removeOwnPasskey() throws { _ = try Parts(try call(AgentOp.ownPasskeyRemove.rawValue, []), 0) }

    /// The origin is set if this vault came from a backup. `lacksCode`: only its password opens it.
    public func state(_ s: Session) throws -> (status: Status, origin: Freshness?, lacksCode: Bool) {
        var p = try call(.state, s, [], 5)
        guard let status = Status(rawValue: try p.number()) else { throw BadMessage() }
        for _ in 0..<2 { _ = try p.number() }
        var o = try Parts(try p.next())
        return (status, o.isEmpty ? nil : try Self.freshness(&o), try p.flag())
    }

    public func items(_ s: Session) throws -> [Item] {
        var all = [Item]()
        var p = try call(.list, s, [], nil)
        while !p.isEmpty {
            var i = try Parts(try p.next(), 13)
            let (id, revision) = (try i.bytes(), try i.bytes())
            let number = try i.number()
            guard let kind = number == 0 ? .note : Kind(rawValue: number) else { throw BadMessage() }
            all.append(Item(
                id: id, revision: revision, kind: kind, title: try i.text(), username: try i.text(),
                sites: try i.each { Site(url: try $0.text(), wholeSite: try $0.flag()) },
                hasSecret: try i.flag(), hasNotes: try i.flag(), hasCode: try i.flag(),
                fields: try i.each { Item.Field(name: try $0.text(), hidden: try $0.flag()) },
                passkeys: try i.each { Item.Passkey(site: try $0.text(), user: try $0.text()) },
                rules: try i.each { try Rule(&$0) }, publicKey: try i.texts().first, damaged: number == 0))
        }
        return all
    }

    /// Only of those that have something there.
    public func shelves(_ s: Session) throws -> [Data: Shelf] {
        var p = try call(.shelves, s, [], nil), all = [Data: Shelf]()
        while !p.isEmpty {
            var i = try Parts(try p.next(), 10), shelf = Shelf()
            let id = try i.bytes()
            (shelf.favorite, shelf.archived, shelf.tags) = (try i.flag(), try i.flag(), try i.texts())
            var times = try Parts(try i.next())
            while !times.isEmpty { shelf.earlier.append(Self.date(try times.number())) }
            var trashed = try Parts(try i.next())
            if !trashed.isEmpty { shelf.trashed = Self.date(try trashed.number()) }
            shelf.space = try i.text()
            (shelf.created, shelf.changed) = (Self.known(try i.number()), Self.known(try i.number()))
            shelf.replaced = try i.each(parts: 4) {
                guard let what = Shelf.Replaced.What(rawValue: try $0.number()) else { throw BadMessage() }
                return Shelf.Replaced(what: what, name: try $0.text(), hidden: try $0.flag(), until: Self.date(try $0.number()))
            }
            all[id] = shelf
        }
        return all
    }
    private static func date(_ seconds: UInt64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }
    private static func known(_ seconds: UInt64) -> Date? { seconds == 0 ? nil : date(seconds) }
    /// With how each one is kept.
    public func keptItems(_ s: Session) throws -> [Item] {
        let shelves = try shelves(s)
        return try items(s).map { i in
            var i = i
            i.shelf = shelves[i.id] ?? Shelf()
            return i
        }
    }
    /// The times are not sent: what was there before stays, or all of it goes, which the agent asks about.
    public func arrange(_ s: Session, _ item: Item, _ shelf: Shelf, forgetting: Bool = false) throws {
        _ = try call(.arrange, s, [
            .bytes(UUID().data), .bytes(item.id), .bytes(item.revision), .flag(shelf.favorite), .flag(shelf.archived), .list(shelf.tags.map(Value.text)), .flag(!forgetting),
            .flag(shelf.trashed != nil), .text(shelf.space),
        ], 3)
    }
    /// The one that everybody has is always there, and the first.
    public func spaces(_ s: Session) throws -> [Space] {
        var p = try call(.vaults, s, [], nil), all = [Space]()
        while !p.isEmpty {
            var v = try Parts(try p.next(), 3)
            all.append(Space(id: try v.text(), name: try v.text()))
            _ = try v.count()
        }
        return all
    }
    /// Nil makes a new one. Returns its `id`.
    public func name(_ s: Session, _ space: String?, _ name: String) throws -> String {
        var p = try call(.nameVault, s, [.list(space.map { [.text($0)] } ?? []), .text(name)], 1)
        return try p.text()
    }
    /// What is in it goes to the one that everybody has, or from there into the trash. Returns how many those were.
    @discardableResult public func drop(_ s: Session, _ space: String, trash: Bool) throws -> Int {
        var p = try call(.dropVault, s, [.text(space), .flag(trash)], 1)
        return try p.count()
    }
    /// Another one like it, without its passkeys, its rules and what was there before.
    public func duplicate(_ s: Session, _ item: Item, title: String) throws -> Data {
        var p = try call(.duplicate, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision), .text(title)], 3)
        return try p.bytes()
    }
    /// Deletes what was put there before this time, for good. Returns how many there were.
    @discardableResult public func emptyTrash(_ s: Session, before: Date = .distantFuture) throws -> Int {
        var p = try call(.emptyTrash, s, [.number(before == .distantFuture ? .max : UInt64(max(0, before.timeIntervalSince1970)))], 1)
        return try p.count()
    }
    /// In case it is never saved.
    public func keepMade(_ s: Session, _ password: String, site: String) throws { _ = try call(.keepMade, s, [.text(site), .text(password)]) }
    /// The latest first.
    public func made(_ s: Session) throws -> [Made] {
        var p = try call(.listMade, s, [], nil), all = [Made]()
        while !p.isEmpty {
            var m = try Parts(try p.next(), 4)
            let id = try m.bytes()
            _ = try m.bytes()
            all.append(Made(id: id, site: try m.text(), date: Self.date(try m.number())))
        }
        return all
    }
    public func files(_ s: Session, of item: Data) throws -> [ItemFile] {
        var p = try call(.files, s, [.bytes(item)], nil), all = [ItemFile]()
        while !p.isEmpty {
            var f = try Parts(try p.next(), 4)
            all.append(ItemFile(id: try f.bytes(), name: try f.text(), size: try f.count(), whole: try f.flag()))
        }
        return all
    }
    /// With the same number again, it is added only once.
    public func addFile(_ s: Session, _ item: Item, _ file: URL, name: String, request: UUID, at path: String = "") throws {
        _ = try call(.addFile, s, [.bytes(request.data), .bytes(item.id), .bytes(item.revision), .text(name), .text(path)], 3, path.isEmpty ? .chosen(file) : nil)
    }
    /// Nothing may be there yet. What is written is not encrypted.
    public func saveFile(_ s: Session, _ item: Item, _ file: ItemFile, to target: URL) throws {
        let partial = target.appendingPathExtension("\(UUID().uuidString.prefix(8)).partial")
        let new = try FileHandle.new(at: partial)
        do {
            _ = try call(.saveFile, s, [.bytes(item.id), .bytes(file.id), .text("")], 0, new)
            try place(partial, at: target)
        } catch {
            unlink(partial.path(percentEncoded: false))
            throw error
        }
    }
    /// For a program that holds the vault itself.
    public func saveFile(_ s: Session, _ item: Item, _ file: ItemFile, at path: String) throws { _ = try call(.saveFile, s, [.bytes(item.id), .bytes(file.id), .text(path)]) }
    public func removeFile(_ s: Session, _ item: Item, _ file: ItemFile) throws { _ = try call(.removeFile, s, [.bytes(item.id), .bytes(item.revision), .bytes(file.id)], 1) }
    /// Only of those that need something.
    public func review(_ s: Session) throws -> [Data: Review] {
        var p = try call(.review, s, [], nil), all = [(id: Data, weak: Bool, group: UInt64, code: Bool)]()
        while !p.isEmpty {
            var i = try Parts(try p.next(), 4)
            all.append((try i.bytes(), try i.flag(), try i.number(), try i.flag()))
        }
        let sizes = Dictionary(all.map { ($0.group, 1) }, uniquingKeysWith: +)
        return Dictionary(all.map { ($0.id, Review(isWeak: $0.weak, others: $0.group == 0 ? 0 : sizes[$0.group, default: 1] - 1, lacksCode: $0.code)) }) { $1 }
    }
    /// Whose password is in a known leak.
    public func quietSpaces(_ s: Session) throws -> Set<String> {
        var p = try Parts(try call(AgentOp.quietSpaces.rawValue, [.number(s.number)]), 1)
        return Set(try p.texts())
    }
    public func setQuiet(_ s: Session, _ space: String, _ on: Bool) throws {
        _ = try Parts(try call(AgentOp.setQuietSpace.rawValue, [.number(s.number), .text(space), .flag(on)]), 0)
    }
    public func leaks(_ s: Session) throws -> [Data] {
        var p = try Parts(try call(AgentOp.leaks.rawValue, [.number(s.number)]), 1)
        var all = try Parts(try p.next()), ids = [Data]()
        while !all.isEmpty { ids.append(try all.bytes()) }
        return ids
    }

    public func reveal(_ s: Session, _ item: Data, _ part: SecretPart) throws -> String {
        var p = try call(.reveal, s, [.bytes(item)] + part.values, 1)
        return try p.text()
    }

    /// The agent uses its own clock, so nobody can collect codes for later.
    public func oneTimeCode(_ s: Session, _ item: Data) throws -> (code: String, secondsLeft: Int) {
        var p = try call(.oneTimeCode, s, [.bytes(item), .number(0)], 2)
        return (try p.text(), try p.count())
    }

    /// The agent puts it on the clipboard. It does not come here.
    public func copy(_ s: Session, _ item: Data, _ part: SecretPart) throws { try copy(s, item, part.values) }
    /// Returns for how many seconds it is still good.
    public func copyCode(_ s: Session, _ item: Data) throws -> Int {
        var p = try Parts(try call(AgentOp.copy.rawValue, [.number(s.number), .bytes(item), .number(4), .number(0)]), 1)
        return try p.count()
    }
    private func copy(_ s: Session, _ item: Data, _ part: [Value]) throws {
        _ = try Parts(try call(AgentOp.copy.rawValue, [.number(s.number), .bytes(item)] + part), 0)
    }
    /// Takes back the question that the agent asks for this window, if there is one.
    public func withdraw() throws { _ = try Parts(try call(AgentOp.withdraw.rawValue, []), 0) }
    /// The page that the owner came from in Chrome, if the search was opened there.
    func searched(_ s: Session) throws -> SearchedPage? {
        var p = try Parts(try call(AgentOp.searched.rawValue, [.number(s.number)]), 1)
        return try p.each(parts: 2) { SearchedPage(site: try $0.text(), items: Set(try $0.ids())) }.first
    }
    func fillSearched(_ s: Session, _ item: Data) throws { _ = try Parts(try call(AgentOp.fillSearched.rawValue, [.number(s.number), .bytes(item)]), 0) }
    func endSearch() throws { _ = try Parts(try call(AgentOp.endSearch.rawValue, []), 0) }
    /// Tells whether the owner is copying something onto paper here.
    public func paper(_ on: Bool) throws { _ = try Parts(try call(AgentOp.paper.rawValue, [.flag(on)]), 0) }

    public func rules() throws -> (rules: Rules, hasTouch: Bool) {
        var p = try Parts(try call(AgentOp.rules.rawValue, []), 6)
        return (try Rules(minutes: try p.number(), touch: try p.flag(), menuBar: try p.flag(), quick: try p.number(), asks: try p.flag()), try p.flag())
    }
    public func setRules(_ r: Rules) throws { _ = try Parts(try call(AgentOp.setRules.rawValue, r.values), 0) }

    public func backups() throws -> Backups {
        var p = try Parts(try call(AgentOp.backups.rawValue, []), 7)
        return try Backups(&p)
    }
    /// Nil for the usual folder.
    public func setBackupFolder(_ f: URL?) throws {
        _ = try Parts(try call(AgentOp.setBackupFolder.rawValue, [.text(f?.path(percentEncoded: false) ?? "")]), 0)
    }
    public func phone() throws -> PhoneState {
        var p = try Parts(try call(AgentOp.phone.rawValue, []), 3)
        return PhoneState(possible: try p.flag(), name: try p.texts().first, opens: try p.flag())
    }
    public func startPairing() throws -> String {
        var p = try Parts(try call(AgentOp.startPairing.rawValue, []), 1)
        return try p.text()
    }
    public func phoneIsThere() throws -> Bool {
        var p = try Parts(try call(AgentOp.phoneThere.rawValue, []), 1)
        return try p.flag()
    }
    public func finishPairing() throws { _ = try Parts(try call(AgentOp.finishPairing.rawValue, []), 0) }
    public func removePhone() throws { _ = try Parts(try call(AgentOp.removePhone.rawValue, []), 0) }

    // MARK: Other devices

    public func sync(_ s: Session) throws -> SyncState {
        var p = try Parts(try call(AgentOp.sync.rawValue, [.number(s.number)]), 1)
        var state = try Parts(try p.next(), 11)
        return try SyncState(&state)
    }
    public func startSync(_ s: Session) throws { _ = try call(.syncFound, s) }
    public func stopSync(_ s: Session) throws { _ = try call(.syncLeave, s) }
    /// What the new device has to read.
    public func invite(_ s: Session) throws -> String { try syncText(.syncInvite, [.number(s.number)]) }
    /// For a phone that reads the picture, to compare the password typed there.
    public func passwordHint(_ s: Session) throws -> Data? {
        var p = try Parts(try call(AgentOp.syncHint.rawValue, [.number(s.number)]), 1)
        var hint = try Parts(try p.next())
        return hint.isEmpty ? nil : try hint.bytes()
    }
    /// Waits for it. Returns the digits to compare.
    public func meet(_ s: Session) throws -> String { try syncText(.syncMeet, [.number(s.number)]) }
    public func admit(_ s: Session) throws { _ = try Parts(try call(AgentOp.syncAdmit.rawValue, [.number(s.number)]), 0) }
    /// On the new device. Returns the digits to compare.
    public func join(_ s: Session, code: String) throws -> String { try syncText(.syncJoin, [.number(s.number), .text(code)]) }
    public func confirmJoin(_ s: Session) throws { _ = try Parts(try call(AgentOp.syncConfirm.rawValue, [.number(s.number)]), 0) }
    /// Opens nothing yet.
    public func newKey(_ s: Session) throws -> String { try syncText(.syncKeyNew, [.number(s.number)]) }
    public func makeKey(_ s: Session, _ code: String, password: String) throws { _ = try Parts(try call(AgentOp.syncKeyMake.rawValue, [.number(s.number), .text(code), .text(password)]), 0) }
    public func showKey(_ s: Session) throws -> String { try syncText(.syncKeyShow, [.number(s.number)]) }
    /// On the new device.
    public func enter(_ s: Session, key: String, password: String) throws { _ = try Parts(try call(AgentOp.syncKeyEnter.rawValue, [.number(s.number), .text(key), .text(password)]), 0) }
    public func part() throws { _ = try Parts(try call(AgentOp.syncPart.rawValue, []), 0) }
    public func removeDevice(_ s: Session, _ device: Data) throws { _ = try call(.syncRemove, s, [.bytes(device)]) }
    /// The owner trusts the devices in the list, although something contradicted itself.
    public func trustDevices(_ s: Session) throws { _ = try call(.syncSettle, s) }
    public func choices(_ s: Session, _ item: Data) throws -> [SyncChoice] {
        var p = try call(.syncChoices, s, [.bytes(item)], nil), all = [SyncChoice]()
        while !p.isEmpty {
            var c = try Parts(try p.next(), 7)
            all.append(try SyncChoice(&c))
        }
        return all
    }
    /// Nil for the version in the vault. `seen` are those that were on the screen.
    public func choose(_ s: Session, _ item: Data, _ wanted: SyncChoice?, seen: [SyncChoice]) throws {
        _ = try call(.syncChoose, s, [.bytes(item), .list(seen.map(\.id.value)), .maybe(wanted?.id.value)])
    }

    // MARK: Other people

    public func sharing(_ s: Session) throws -> Sharing {
        var p = try Parts(try call(AgentOp.share.rawValue, [.number(s.number)]), 4), spaces = try call(.shareVaults, s, [], 2)
        return try Sharing(&p, spaces: &spaces)
    }
    /// What the other person has to read.
    public func invitePerson(_ s: Session) throws -> String { try syncText(.shareInvite, [.number(s.number)]) }
    /// Waits for them. Returns the digits to compare.
    public func meetPerson(_ s: Session) throws -> String { try syncText(.shareMeet, [.number(s.number)]) }
    /// On the other side. Returns the digits to compare.
    public func joinPerson(_ s: Session, code: String) throws -> String { try syncText(.shareJoin, [.number(s.number), .text(code)]) }
    public func keepPerson(_ s: Session, name: String) throws { _ = try Parts(try call(AgentOp.shareKeep.rawValue, [.number(s.number), .text(name)]), 0) }
    /// `none` takes it back.
    public func share(_ s: Session, _ item: Data, with person: Data, _ role: Sharing.Role, programs: Bool = false) throws {
        _ = try call(.shareItem, s, [.bytes(item), .bytes(person), .number(Sharing.number(role, programs: programs))])
    }
    /// A vault with all that is in it, also what comes into it later.
    public func share(_ s: Session, _ space: Space, with person: Data, _ role: Sharing.Role, programs: Bool = false) throws {
        _ = try call(.shareVault, s, [.text(space.id), .bytes(person), .number(Sharing.number(role, programs: programs))])
    }
    /// Gives up what was changed here in an item of someone else.
    public func follow(_ s: Session, _ item: Data) throws { _ = try call(.shareFollow, s, [.bytes(item)]) }
    public func forget(_ s: Session, _ person: Data) throws { _ = try call(.shareForget, s, [.bytes(person)]) }

    private func syncText(_ op: AgentOp, _ arguments: [Value]) throws -> String {
        var p = try Parts(try call(op.rawValue, arguments), 1)
        return try p.text()
    }

    /// Repeating it with the same request saves only once.
    ///
    /// Whether the independent note could be updated shows in `state`, as after every change.
    public func add(_ s: Session, request: UUID, _ kind: Kind, _ patch: Patch) throws -> Data {
        var p = try call(.add, s, [.bytes(request.data), .number(kind.rawValue), patch.value], 3)
        return try p.bytes()
    }

    public func edit(_ s: Session, _ item: Item, _ patch: Patch) throws {
        _ = try call(.edit, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision), patch.value], 3)
    }

    public func delete(_ s: Session, _ item: Item) throws {
        _ = try call(.delete, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision)], 1)
    }

    /// Made inside the vault. The private half never has to be anywhere else.
    public func makeSSHKey(_ s: Session, title: String) throws -> Data {
        var p = try call(.makeSshKey, s, [.bytes(UUID().data), .text(title)], 3)
        return try p.bytes()
    }

    /// A new rule, or a change of the one with the same id. Asks the owner either way.
    public func allow(_ s: Session, _ item: Item, _ rule: Rule) throws {
        _ = try call(.setRule, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision), rule.value], 3)
    }
    /// Asks nothing: stopping must be easy.
    public func remove(_ s: Session, _ item: Item, _ rule: Rule) throws {
        _ = try call(.removeRule, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision), .bytes(rule.id)], 3)
    }
    /// The latest first.
    public func activity(_ s: Session) throws -> [Use] {
        var all = [Use]()
        var p = try Parts(try call(AgentOp.activity.rawValue, [.number(s.number)]))
        while !p.isEmpty {
            var u = try Parts(try p.next(), 6)
            all.append(try Use(&u))
        }
        return all
    }

    package func suggestions(_ s: Session) throws -> [Suggestion] {
        var p = try Parts(try call(AgentOp.suggestions.rawValue, [.number(s.number)]), 1)
        return try p.each(parts: 5) { try Suggestion(&$0) }
    }

    /// The code counts only once it has been confirmed, with what was read back from where the owner keeps it.
    public func prepareRecovery(_ s: Session, _ c: Credential) throws -> String {
        var p = try call(.prepareRecovery, s, c.values, 1)
        return try p.text()
    }
    public func confirmRecovery(_ s: Session, kept: String) throws -> Bool {
        var p = try call(.confirmRecovery, s, [.text(kept)], 1)
        return try p.flag()
    }

    public func prepareRotation(_ s: Session, _ c: Credential) throws -> String {
        var p = try call(.prepareRotation, s, c.values, 1)
        return try p.text()
    }
    /// Leaves the vault locked. Returns whether the replacement is completely finished.
    public func rotate(_ s: Session, kept: String, newPassword: String) throws -> Bool {
        var p = try call(.rotate, s, [.text(kept), .text(newPassword)], 1)
        return try p.flag()
    }
    public func cancelRotation(_ s: Session) throws { _ = try call(.cancelRotation, s) }

    public func backup(_ s: Session, to file: URL, _ c: Credential) throws -> Report {
        guard !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { throw Failure.alreadyExists }
        // Under the owner's name there must never be anything but a whole backup.
        let partial = file.appendingPathExtension("\(UUID().uuidString.prefix(8)).partial")
        let new = try FileHandle.new(at: partial)
        do {
            let report = try report(call(.backup, s, [.text("")] + c.values, 2, new))
            try place(partial, at: file)
            return report
        } catch {
            unlink(partial.path(percentEncoded: false))
            throw error
        }
    }
    /// Open files, so that what was checked is what is restored, whatever has its name by then.
    public func verifyBackup(_ file: FileHandle, _ c: Credential) throws -> Report {
        try report(call(.verifyBackup, [.text("")] + c.values, 2, file))
    }
    /// `settingAside` replaces a locked vault that was not refused. It stays on disk.
    public func restore(_ file: FileHandle, _ c: Credential, newPassword: String, settingAside: Bool = false) throws -> Report {
        try report(call(.restore, [.text("")] + c.values + [.text(newPassword), .flag(settingAside)], 2, file))
    }

    /// Vaults to rescue from: the one in use first, then the latest.
    public func rescuable() throws -> [Rescuable] {
        var all = [Rescuable]()
        var p = try call(.listRescuable, [], nil)
        while !p.isEmpty {
            var r = try Parts(try p.next(), 3)
            all.append(Rescuable(place: try r.bytes(), changed: Date(timeIntervalSince1970: Double(try r.number())), inUse: try r.flag()))
        }
        return all
    }
    public func examine(_ r: Rescuable, _ c: Credential) throws -> Found {
        var p = try call(.examine, [.bytes(r.place)] + c.values, 3)
        return Found(items: try p.count(), lost: try p.count(), changes: try p.count())
    }
    /// Works only for what `examine` has just shown. Leaves the new vault locked.
    public func rescue(_ r: Rescuable, _ c: Credential, newPassword: String) throws {
        _ = try call(.rescue, [.bytes(r.place)] + c.values + [.text(newPassword)])
    }

    public func previewImport(_ s: Session, _ file: URL) throws -> ImportPreview {
        var p = try call(.previewImport, s, [.text("")], 4, .chosen(file))
        let items = try p.each(parts: 4) {
            let (title, username, site, twin) = (try $0.text(), try $0.text(), try $0.text(), try $0.number())
            guard let twin = ImportPreview.Twin(rawValue: twin) else { throw BadMessage() }
            return ImportPreview.Named(title: title, username: username, site: site, twin: twin)
        }
        let archived = try p.count()
        let left = try p.each { ImportPreview.Left(reason: try $0.number(), count: try $0.count()) }
        return ImportPreview(items: items, archived: archived, left: left, rows: try p.counts())
    }
    /// `chosen` are places in the list that was read last.
    public func commitImport(_ s: Session, request: UUID, _ chosen: Set<Int>) throws {
        _ = try call(.commitImport, s, [.bytes(request.data), .list(chosen.sorted().map { .number(UInt64($0)) })], 1)
    }

    public func strength(_ password: String) throws -> Strength {
        var p = try call(.checkPassword, [.text(password)], 2)
        return Strength(score: try p.count(), isEnough: try p.flag())
    }
    /// To be joined by "-". One by one, because some words have a "-" of their own.
    public func suggestWords() throws -> [String] {
        var p = try call(.suggestPassword, [], 6)
        return try (0..<6).map { _ in try p.text() }
    }

    private func report(_ parts: Parts) throws -> Report {
        var p = parts
        return Report(items: try p.count(), freshness: try Self.freshness(&p))
    }
    private static func freshness(_ p: inout Parts) throws -> Freshness {
        guard let f = Freshness(rawValue: try p.number()) else { throw BadMessage() }
        return f
    }
}

/// The app opens what the owner chose and hands over the open file. The agent never gets a path, needs
/// no permission of its own for that folder, and cannot be sent to a file the owner did not choose.
extension FileHandle {
    static func chosen(_ file: URL) throws -> FileHandle {
        try open(file, O_RDONLY)
    }
    /// Never over an existing file.
    static func new(at file: URL) throws -> FileHandle {
        try open(file, O_RDWR | O_CREAT | O_EXCL)
    }
    private static func open(_ file: URL, _ flags: Int32) throws -> FileHandle {
        let fd = Foundation.open(file.path(percentEncoded: false), flags | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw errno == ENOENT ? Failure.notFound : errno == EEXIST ? .alreadyExists : .storage }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// Gives a finished file its name, and never replaces another file.
func place(_ made: URL, at file: URL) throws {
    let (from, to) = (made.path(percentEncoded: false), file.path(percentEncoded: false))
    if renamex_np(from, to, UInt32(RENAME_EXCL)) != 0 {
        guard errno == ENOTSUP else { throw errno == EEXIST ? Failure.alreadyExists : .storage }
        // Some external drives cannot do that: take the name first, then replace our own empty file.
        _ = try FileHandle.new(at: file)
        guard rename(from, to) == 0 else {
            unlink(to)
            throw Failure.storage
        }
    }
    let folder = open(file.deletingLastPathComponent().path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
    fsync(folder) // not every drive can; the file itself is already safe
    close(folder)
}

extension UUID {
    package var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}
