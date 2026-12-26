import Foundation
import GluonFFI

/// Carries one message to the vault. The only part that changes when the vault moves to its own process.
public protocol VaultTransport: Sendable {
    func send(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8]) throws -> VaultReply
}

public struct VaultReply: Sendable {
    let value: Value
}

/// The vault in this process.
public struct LocalTransport: VaultTransport {
    public init() {}

    public func send(_ handle: UInt64, _ op: UInt32, _ request: consuming [UInt8]) throws -> VaultReply {
        var out = GlBuf(ptr: nil, len: 0)
        let code = request.withUnsafeMutableBytes { b in
            defer { memset_s(b.baseAddress, b.count, 0, b.count) }
            return gl_call(handle, op, b.baseAddress?.assumingMemoryBound(to: UInt8.self), b.count, &out)
        }
        defer { gl_buf_free(out) }
        guard code == 0 else { throw Failure(rawValue: code) ?? .badRequest }
        return VaultReply(value: try Value(reading: UnsafeRawBufferPointer(start: out.ptr, count: out.len)))
    }
}

/// One opened vault folder. Calls may take most of a second and must not run on the main thread.
public struct VaultClient: Sendable {
    let transport: any VaultTransport
    let handle: UInt64

    /// Valid until the next lock.
    public struct Session: Equatable, Sendable {
        let number: UInt64
    }

    public static func open(_ folder: URL, through transport: any VaultTransport = LocalTransport()) throws -> (VaultClient, Situation) {
        var p = try call(transport, 0, .open, [.text(folder.path(percentEncoded: false))], 2)
        let client = VaultClient(transport: transport, handle: try p.number())
        guard let situation = Situation(rawValue: try p.number()) else { throw BadMessage() }
        return (client, situation)
    }

    private static func call(_ t: any VaultTransport, _ handle: UInt64, _ op: Op, _ arguments: [Value], _ parts: Int?) throws -> Parts {
        let request = Value.list(arguments)
        var bytes = [UInt8]()
        bytes.reserveCapacity(request.room)
        request.write(to: &bytes)
        return try Parts(try t.send(handle, op.rawValue, bytes).value, parts)
    }

    private func call(_ op: Op, _ arguments: [Value] = [], _ parts: Int? = 0) throws -> Parts {
        try Self.call(transport, handle, op, arguments, parts)
    }
    private func call(_ op: Op, _ s: Session, _ arguments: [Value] = [], _ parts: Int? = 0) throws -> Parts {
        try call(op, [.number(s.number)] + arguments, parts)
    }

    public func close() throws { _ = try call(.close) }
    public func lock() throws { _ = try call(.lock) }
    /// `startingOver` sets a locked vault aside. It stays on disk.
    public func create(password: String, startingOver: Bool = false) throws {
        _ = try call(.create, [.text(password), .number(startingOver ? 1 : 0)])
    }

    public func unlock(_ c: Credential) throws -> (Session, Status) {
        var p = try call(.unlock, c.values, 2)
        let s = Session(number: try p.number())
        guard let status = Status(rawValue: try p.number()) else { throw BadMessage() }
        return (s, status)
    }

    /// Set if this vault came from a backup.
    public func origin(_ s: Session) throws -> Freshness? {
        var p = try call(.state, s, [], 4)
        for _ in 0..<3 { _ = try p.number() }
        var o = try Parts(try p.next())
        return o.isEmpty ? nil : try Self.freshness(&o)
    }

    public func items(_ s: Session) throws -> [Item] {
        var all = [Item]()
        var p = try call(.list, s, [], nil)
        while !p.isEmpty {
            var i = try Parts(try p.next(), 11)
            let (id, revision) = (try i.bytes(), try i.bytes())
            let number = try i.number()
            guard let kind = number == 0 ? .note : Kind(rawValue: number) else { throw BadMessage() }
            all.append(Item(
                id: id, revision: revision, kind: kind, title: try i.text(), username: try i.text(),
                sites: try i.each { Site(url: try $0.text(), wholeSite: try $0.flag()) },
                hasSecret: try i.flag(), hasNotes: try i.flag(), hasCode: try i.flag(),
                fields: try i.each { Item.Field(name: try $0.text(), hidden: try $0.flag()) },
                passkeys: try i.each { Item.Passkey(site: try $0.text(), user: try $0.text()) }, damaged: number == 0))
        }
        return all
    }

    public func reveal(_ s: Session, _ item: Data, _ part: SecretPart) throws -> String {
        let (n, index): (UInt64, Int) = switch part {
        case .secret: (1, 0)
        case .notes: (2, 0)
        case .field(let i): (3, i)
        }
        var p = try call(.reveal, s, [.bytes(item), .number(n), .number(UInt64(index))], 1)
        return try p.text()
    }

    public func oneTimeCode(_ s: Session, _ item: Data, at time: Date) throws -> (code: String, secondsLeft: Int) {
        var p = try call(.oneTimeCode, s, [.bytes(item), .number(UInt64(max(0, time.timeIntervalSince1970)))], 2)
        return (try p.text(), try p.count())
    }

    /// Repeating it with the same request saves only once.
    ///
    /// Like every change, also returns whether the independent note could be updated.
    public func add(_ s: Session, request: UUID, _ kind: Kind, _ patch: Patch) throws -> (Data, Bool) {
        var p = try call(.add, s, [.bytes(request.data), .number(kind.rawValue), patch.value], 3)
        let id = try p.bytes()
        _ = try p.bytes()
        return (id, try p.flag())
    }

    public func edit(_ s: Session, _ item: Item, _ patch: Patch) throws -> Bool {
        var p = try call(.edit, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision), patch.value], 3)
        for _ in 0..<2 { _ = try p.bytes() }
        return try p.flag()
    }

    public func delete(_ s: Session, _ item: Item) throws -> Bool {
        var p = try call(.delete, s, [.bytes(UUID().data), .bytes(item.id), .bytes(item.revision)], 1)
        return try p.flag()
    }

    /// The code counts only once it has been typed back.
    public func prepareRecovery(_ s: Session, _ c: Credential) throws -> String {
        var p = try call(.prepareRecovery, s, c.values, 1)
        return try p.text()
    }
    public func confirmRecovery(_ s: Session, typed: String) throws -> Bool {
        var p = try call(.confirmRecovery, s, [.text(typed)], 1)
        return try p.flag()
    }

    public func prepareRotation(_ s: Session, _ c: Credential) throws -> String {
        var p = try call(.prepareRotation, s, c.values, 1)
        return try p.text()
    }
    /// Leaves the vault locked. Returns whether the replacement is completely finished.
    public func rotate(_ s: Session, typed: String, newPassword: String) throws -> Bool {
        var p = try call(.rotate, s, [.text(typed), .text(newPassword)], 1)
        return try p.flag()
    }
    public func cancelRotation(_ s: Session) throws { _ = try call(.cancelRotation, s) }

    public func backup(_ s: Session, to file: URL, _ c: Credential) throws -> Report {
        try report(call(.backup, s, [file.value] + c.values, 2))
    }
    public func verifyBackup(_ file: URL, _ c: Credential) throws -> Report {
        try report(call(.verifyBackup, [file.value] + c.values, 2))
    }
    /// `settingAside` replaces a locked vault that was not refused. It stays on disk.
    public func restore(_ file: URL, _ c: Credential, newPassword: String, settingAside: Bool = false) throws -> Report {
        try report(call(.restore, [file.value] + c.values + [.text(newPassword), .number(settingAside ? 1 : 0)], 2))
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
        var p = try call(.previewImport, s, [file.value], 3)
        let (items, archived) = (try p.count(), try p.count())
        let left = try p.each { "\(ImportPreview.describe(try $0.number())): \(try $0.number())件" }
        return ImportPreview(items: items, archived: archived, left: left)
    }
    public func commitImport(_ s: Session, request: UUID) throws -> Bool {
        var p = try call(.commitImport, s, [.bytes(request.data)], 1)
        return try p.flag()
    }

    public func isStrong(_ password: String) throws -> Bool {
        var p = try call(.checkPassword, [.text(password)], 2)
        _ = try p.number()
        return try p.flag()
    }
    public func suggestPassword() throws -> String {
        var p = try call(.suggestPassword, [], 1)
        return try p.text()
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

private extension URL {
    var value: Value { .text(path(percentEncoded: false)) }
}

private extension UUID {
    var data: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}
