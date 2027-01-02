import Foundation
import GluonCore
import GluonFFI

/// The vault on this phone: a copy of the owner's, with keys and a password of its own. Here the app and the
/// extension hold it themselves, because a phone has nothing that could run beside them as the agent does on a Mac.
/// Calls block, one at a time. Whoever is done closes it: the file belongs to one program at a time.
actor PhoneVault {
    /// What an unlock with the password leaves behind for the next one with a face or a finger.
    struct Kept: Sendable {
        let secret: Data
        let box: Data
    }
    struct Login: Sendable, Hashable, Identifiable {
        let id: Data
        let revision: Data
        let title: String
        let username: String
    }
    struct Passkey: Sendable, Hashable, Identifiable {
        let id: Data
        let revision: Data
        let title: String
        /// What the site called the account.
        let user: String
        let credential: Data
    }
    /// A site that asks for a passkey. Only the browser knows that the page belongs to it.
    struct SignIn: Sendable {
        let site: String
        let hash: Data
        /// Empty if any will do.
        let allowed: [Data]
        fileprivate var credentials: Value { .list(allowed.map(Value.bytes)) }
    }
    struct Signed: Sendable, Equatable {
        let userHandle: Data
        let authenticatorData: Data
        let signature: Data
    }
    /// A site that wants a new passkey for an account.
    struct NewPasskey: Sendable, Equatable {
        let site: String
        let userName: String
        let userHandle: Data
        /// The site takes no other beside one of these.
        let excluded: [Data]
        /// COSE numbers, as the site gives them: all that matter are negative.
        let algorithms: [Int]
        fileprivate var values: [Value] {
            [.text(userName), .bytes(userHandle), .list(excluded.map(Value.bytes)), .list(algorithms.filter { $0 < 0 }.map { .number(UInt64(-$0)) })]
        }
    }
    enum Registered: Sendable, Equatable {
        case passkey(credential: Data, attestation: Data)
        /// There is one already that the site excludes.
        case excluded
    }
    enum Page: Sendable, Equatable {
        case address(String), host(String)
        fileprivate var values: [Value] {
            switch self {
            case .address(let a): [.number(1), .text(a)]
            case .host(let h): [.number(2), .text(h)]
            }
        }
    }

    private let home: Home
    /// Only tests look at it from outside.
    private(set) var handle: UInt64?
    private var session: UInt64 = 0

    init(_ home: Home) { self.home = home }

    /// What there is. Opens the file if it is not open.
    func look() throws -> Situation {
        close()
        try home.prepare()
        var p = try Parts(try Raw.call(0, .open, [.text(home.folder.path(percentEncoded: false)), .text(home.group)]), 2)
        let new = try p.number()
        guard let s = Situation(rawValue: try p.number()) else { throw BadMessage() }
        handle = new
        return s
    }

    /// Locks, and lets go of the file.
    func close() {
        if let handle { _ = try? Raw.call(handle, .close, []) }
        (handle, session) = (nil, 0)
    }

    /// Fills this phone from a backup that was made on the Mac. What was here before is replaced only once the new
    /// one is complete.
    func bring(_ backup: URL, _ c: Credential, newPassword: String) throws -> Int {
        guard handle != nil else { throw Failure.sessionExpired }
        _ = try ask(.lock)
        var p = try ask(.restore, [.text(backup.path(percentEncoded: false))] + c.asked + [.text(newPassword), .flag(true)], 2)
        let items = try p.count()
        dropOthers()
        return items
    }

    /// An empty vault, for one that is filled by sync. A backup would not do: its items get new numbers, and
    /// then those that changed since would be there twice.
    func startEmpty(password: String) throws {
        guard let handle else { throw Failure.sessionExpired }
        _ = try ask(.lock)
        try VaultClient(Direct(handle: handle)).create(password: password, startingOver: true)
        dropOthers()
    }

    /// Whether this is the password that the Mac meant with what it showed. Of the wrong ones, one in 1024 passes.
    func fits(_ password: String, _ hint: Data) throws -> Bool {
        var p = try Parts(try Raw.call(0, .passwordFits, [.text(password), .bytes(hint)]), 1)
        return try p.flag()
    }

    /// A Mac keeps a vault that was replaced. Here it is only an older copy, and one more thing to steal.
    private func dropOthers() {
        guard var all = try? ask(.listRescuable, [], nil) else { return }
        while !all.isEmpty {
            guard var r = try? Parts(try all.next(), 3), let place = try? r.bytes(), (try? r.number()) != nil, let used = try? r.flag() else { return }
            if !used, place.count == 16 { home.drop(place) }
        }
    }

    func unlock(password: String) throws -> Kept {
        var p = try ask(.unlockKeeping, [.text(password)], 4)
        (session, _) = (try p.number(), try p.number())
        return Kept(secret: try p.bytes(), box: try p.bytes())
    }
    func unlock(_ k: Kept) throws {
        var p = try ask(.unlockKept, [.bytes(k.secret), .bytes(k.box)], 2)
        session = try p.number()
    }

    /// 0 while it is locked.
    var current: UInt64 { session }
    /// For what goes on beside the screens. Only in the session that it began in.
    func pass(_ s: UInt64, _ op: Op, _ values: [Value]) throws -> Data {
        guard let handle, s != 0, s == session else { throw Failure.sessionExpired }
        return try Raw.reply(handle, op.rawValue, Raw.bytes([.number(s)] + values)) { Data($0) }
    }

    func items() throws -> [Item] { try VaultClient(Direct(handle: try opened())).keptItems(.init(number: session)) }
    /// What iOS may show above the keyboard. Put together here, so that no name of an item can slip in.
    func suggestions() throws -> [Suggestion] {
        var all = [Suggestion](), sites = [String](), listed = Set<Data>()
        for i in try items() where !i.damaged && !i.shelf.isAway {
            listed.insert(i.id)
            for k in i.passkeys where !sites.contains(k.site) { sites.append(k.site) }
            // Only from these does the vault fill in pages.
            guard i.kind == .login else { continue }
            var seen = Set<String>()
            for s in i.sites {
                // Two saved addresses can be the same place.
                var p = try Parts(try Raw.call(0, .siteOrigin, [.text(s.url)]), 1)
                guard let origin = try p.texts().first, seen.insert(origin).inserted else { continue }
                if i.hasSecret { all.append(.init(.password, site: origin, user: i.username.visible, item: i.id)) }
                if i.hasCode { all.append(.init(.code, site: origin, user: i.username.visible, item: i.id)) }
            }
        }
        for s in sites {
            var p = try ask(.passkeyMatch, [.number(session), .text(s), .list([])], nil)
            while !p.isEmpty {
                var k = try Parts(try p.next(), 6)
                let (id, _, _, user) = (try k.bytes(), try k.bytes(), try k.text(), try k.text())
                let (credential, handle) = (try k.bytes(), try k.bytes())
                if listed.contains(id) { all.append(.init(.passkey(credential: credential, userHandle: handle), site: s, user: user.visible, item: id)) }
            }
        }
        return all
    }
    func review() throws -> [Data: Review] { try VaultClient(Direct(handle: try opened())).review(.init(number: session)) }

    /// With the same number again, it is added only once.
    func add(_ kind: Kind, _ patch: Patch, request: UUID) throws -> Data {
        try VaultClient(Direct(handle: try opened())).add(.init(number: session), request: request, kind, patch)
    }
    /// Refused if the item is no longer the one that was looked at.
    func edit(_ item: Item, _ patch: Patch) throws { try VaultClient(Direct(handle: try opened())).edit(.init(number: session), item, patch) }
    func spaces() throws -> [Space] { try VaultClient(Direct(handle: try opened())).spaces(.init(number: session)) }
    func name(_ space: Space?, _ name: String) throws -> String { try VaultClient(Direct(handle: try opened())).name(.init(number: session), space?.id, name) }
    func drop(_ space: Space, trash: Bool) throws { try VaultClient(Direct(handle: try opened())).drop(.init(number: session), space.id, trash: trash) }
    func arrange(_ item: Item, _ shelf: Shelf) throws { try VaultClient(Direct(handle: try opened())).arrange(.init(number: session), item, shelf) }
    func duplicate(_ item: Item, title: String) throws { _ = try VaultClient(Direct(handle: try opened())).duplicate(.init(number: session), item, title: title) }
    func emptyTrash(before: Date = .distantFuture) throws { try VaultClient(Direct(handle: try opened())).emptyTrash(.init(number: session), before: before) }
    func files(_ item: Item) throws -> [ItemFile] { try VaultClient(Direct(handle: try opened())).files(.init(number: session), of: item.id) }
    func add(_ file: URL, name: String, to item: Item, request: UUID) throws {
        try VaultClient(Direct(handle: try opened())).addFile(.init(number: session), item, file, name: name, request: request, at: file.path(percentEncoded: false))
    }
    /// Nothing may be there yet.
    func save(_ file: ItemFile, of item: Item, to place: URL) throws { try VaultClient(Direct(handle: try opened())).saveFile(.init(number: session), item, file, at: place.path(percentEncoded: false)) }
    func remove(_ file: ItemFile, of item: Item) throws { try VaultClient(Direct(handle: try opened())).removeFile(.init(number: session), item, file) }
    /// A password that was made, in case it is never saved.
    func keepMade(_ password: String, site: String) throws { try VaultClient(Direct(handle: try opened())).keepMade(.init(number: session), password, site: site) }
    func made() throws -> [Made] { try VaultClient(Direct(handle: try opened())).made(.init(number: session)) }
    /// Six words, for a password that is easy to type. Needs no vault.
    static func words() throws -> String {
        var (p, all) = (try Parts(try Raw.call(0, .suggestPassword, []), 6), [String]())
        while !p.isEmpty { all.append(try p.text()) }
        return all.joined(separator: "-")
    }
    func words() throws -> [String] { try VaultClient(Direct(handle: try opened())).suggestWords() }
    func delete(_ item: Item) throws { try VaultClient(Direct(handle: try opened())).delete(.init(number: session), item) }

    func reveal(_ item: Data, _ part: SecretPart) throws -> String {
        try VaultClient(Direct(handle: try opened())).reveal(.init(number: session), item, part)
    }
    func code(_ item: Data, at now: Date) throws -> (code: String, left: Int) {
        var p = try ask(.oneTimeCode, [.number(session), .bytes(item), .number(now.seconds)], 2)
        return (try p.text(), try p.count())
    }

    // For the extension. The vault compares the page itself, also with the item that was chosen.

    func logins(_ wanted: Wanted, _ page: Page) throws -> [Login] {
        var p = try ask(.match, [.number(session), .number(wanted.rawValue)] + page.values, nil)
        var all = [Login]()
        while !p.isEmpty {
            var i = try Parts(try p.next(), 5)
            all.append(Login(id: try i.bytes(), revision: try i.bytes(), title: try i.text(), username: try i.text()))
        }
        return all
    }
    func password(_ page: Page, _ l: Login) throws -> (user: String, password: String) {
        var p = try fill(.password, page, l, at: Date())
        return (try p.text(), try p.text())
    }
    func code(_ page: Page, _ l: Login, at now: Date) throws -> String {
        var p = try fill(.code, page, l, at: now)
        return try p.text()
    }
    func passkeys(_ s: SignIn) throws -> [Passkey] {
        var p = try ask(.passkeyMatch, [.number(session), .text(s.site), s.credentials], nil)
        var all = [Passkey]()
        while !p.isEmpty {
            var i = try Parts(try p.next(), 6)
            all.append(Passkey(id: try i.bytes(), revision: try i.bytes(), title: try i.text(), user: try i.text(), credential: try i.bytes()))
        }
        return all
    }
    /// States that the owner was verified, so only right after a face or a finger.
    func sign(_ s: SignIn, _ k: Passkey) throws -> Signed {
        var p = try ask(.passkeySign, [.number(session), .text(s.site), .bytes(s.hash), s.credentials, .bytes(k.id), .bytes(k.revision), .bytes(k.credential)], 3)
        return Signed(userHandle: try p.bytes(), authenticatorData: try p.bytes(), signature: try p.bytes())
    }
    /// Whether it could be made at all. Needs no open vault, so nobody is asked in vain.
    static func check(_ n: NewPasskey) throws { _ = try Raw.call(0, .passkeyCheck, [.text(n.site), .list([.list(n.values)])]) }
    /// On disk before the site hears of it. Always an item of its own: unlike on the Mac, nothing here
    /// remembers the one from a moment ago whose answer the site has lost. States that the owner was verified, as `sign`.
    func make(_ n: NewPasskey) throws -> Registered {
        // Any clock that only goes forward will do.
        let asked = [.number(session), .number(UInt64(ProcessInfo.processInfo.systemUptime)), .text(n.site)] + n.values
        var plan = try ask(.passkeyPlan, asked, 2)
        let kind = try plan.number()
        let there = try plan.each(parts: 4) {
            let which = Value.list([.bytes(try $0.bytes()), .bytes(try $0.bytes())])
            _ = (try $0.text(), try $0.text()) // its name and the account
            return which
        }
        if kind == 2 { return .excluded }
        var p = try ask(.passkeyCreate, asked + [.list(there)], 2)
        return .passkey(credential: try p.bytes(), attestation: try p.bytes())
    }

    /// The page as it is saved with an item. Nil if nothing may be filled in there.
    static func origin(_ page: Page) throws -> String? {
        var p = try Parts(try Raw.call(0, .pageOrigin, page.values), 2)
        return try p.texts().first
    }
    /// Only then may something be changed here: it would be lost with the next backup from the Mac.
    func syncs() throws -> Bool {
        var p = try ask(.syncState, [.number(session)], 3)
        return try p.number() == SyncState.Situation.on.rawValue
    }

    private func fill(_ wanted: Wanted, _ page: Page, _ l: Login, at now: Date) throws -> Parts {
        try ask(.fill, [.number(session), .number(wanted.rawValue)] + page.values + [.bytes(l.id), .bytes(l.revision), .number(now.seconds)], 2)
    }

    private func opened() throws -> UInt64 {
        guard let handle, session != 0 else { throw Failure.sessionExpired }
        return handle
    }
    private func ask(_ op: Op, _ values: [Value] = [], _ parts: Int? = 0) throws -> Parts {
        guard let handle else { throw Failure.sessionExpired }
        return try Parts(try Raw.call(handle, op, values), parts)
    }
}

/// So that lists and values are read by the same code as on the Mac.
struct Direct: VaultTransport {
    let handle: UInt64
    func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
        VaultReply(value: try Raw.call(handle, op, request))
    }
    func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) {}
}

enum Raw {
    static func call(_ handle: UInt64, _ op: Op, _ values: [Value]) throws -> Value {
        try call(handle, op.rawValue, bytes(values))
    }
    static func call(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8]) throws -> Value {
        try reply(handle, op, request) { try Value(reading: $0) }
    }
    static func bytes(_ values: [Value]) -> [UInt8] {
        let request = Value.list(values)
        var bytes = [UInt8]()
        bytes.reserveCapacity(request.room)
        request.write(to: &bytes)
        return bytes
    }
    static func reply<T>(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8], _ read: (UnsafeRawBufferPointer) throws -> T) throws -> T {
        var bytes = request
        defer { bytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        var out = GlBuf(ptr: nil, len: 0)
        let code = bytes.withUnsafeBufferPointer { gl_call(handle, op, $0.baseAddress, $0.count, &out) }
        defer { gl_buf_free(out) } // wipes it
        guard code == 0, let p = out.ptr else { throw Failure(rawValue: code) ?? .badRequest }
        return try read(UnsafeRawBufferPointer(start: p, count: out.len))
    }
}

private extension Credential {
    var asked: [Value] {
        switch self {
        case .password(let s): [.number(1), .text(s)]
        case .recoveryCode(let s): [.number(2), .text(s)]
        }
    }
}
private extension Date {
    var seconds: UInt64 { UInt64(max(0, timeIntervalSince1970)) }
}
