import CryptoKit
import Foundation
#if os(macOS)
@testable import GluonAgentCore // the phone's tests hold these files themselves
#endif
@testable import GluonCore
@testable import GluonPhoneLink

/// Behaves like `sync/worker.js`, in memory.
actor FakeServer: SyncServing {
    struct Down: Error {}
    private struct Group {
        var messages: [Data] = []
        var access: [String: Character] = [:]
    }
    private struct Box {
        var write = "", fetch = "", body = Data(), misses = 0
    }
    private var groups: [String: Group] = [:]
    private var boxes: [String: Box] = [:]
    var boxCount: Int { boxes.count }
    private(set) var asked = 0
    private var down = false
    func set(down: Bool) { self.down = down }
    var all: Data { groups.values.flatMap(\.messages).reduce(Data(), +) }

    func ask(_ q: SyncQuestion) async throws -> (status: Int, body: Data) {
        asked += 1
        if down { throw Down() }
        return group(q.group, q.at, q.pass, q.send)
    }
    func ask(_ q: KeyQuestion) throws -> (status: Int, body: Data) {
        asked += 1
        if down { throw Down() }
        if q.path.hasPrefix("/v1/box/") { return box(String(q.path.dropFirst(8)), q) }
        let parts = q.path.dropFirst(4).split(separator: "?at=")
        return group(String(parts[0]), UInt64(parts[1].prefix { $0 != "&" })!, q.pass, q.method == "POST" ? (access: q.header?.value, body: q.body) : nil)
    }
    private func box(_ name: String, _ q: KeyQuestion) -> (status: Int, body: Data) {
        let who = Self.digest(q.pass)
        switch q.method {
        case "GET":
            if let b = boxes[name], b.misses >= 10 { return (429, Data()) }
            guard let b = boxes[name], b.fetch == who else {
                boxes[name]?.misses += 1
                return (404, Data())
            }
            return (200, b.body)
        case "PUT":
            if let b = boxes[name], b.write != who { return (403, Data()) }
            boxes[name] = Box(write: who, fetch: q.header!.value, body: q.body)
        default:
            if boxes[name]?.write == who { boxes[name] = nil }
        }
        return (200, Data())
    }
    private static func digest(_ pass: String) -> String {
        let pass = Data(stride(from: 0, to: pass.utf8.count, by: 2).map { i in
            let from = pass.index(pass.startIndex, offsetBy: i)
            return UInt8(pass[from..<pass.index(from, offsetBy: 2)], radix: 16)!
        })
        return SHA256.hash(data: pass).map { String(format: "%02x", $0) }.joined()
    }
    private func group(_ name: String, _ at: UInt64, _ pass: String, _ send: (access: String?, body: Data)?) -> (status: Int, body: Data) {
        var group = groups[name] ?? Group()
        defer { groups[name] = group }
        let may = group.access[Self.digest(pass)]
        if may == nil, !group.access.isEmpty { return (403, Data()) }
        let at = Int(at)
        guard let post = send else {
            return (200, group.messages.dropFirst(at).reduce(into: Data()) { all, m in
                withUnsafeBytes(of: UInt32(m.count).bigEndian) { all.append(contentsOf: $0) }
                all.append(m)
            })
        }
        guard at == group.messages.count else { return (409, Data()) }
        var rest = post.body[...]
        while !rest.isEmpty {
            let n = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            group.messages.append(Data(rest.dropFirst(4).prefix(n)))
            rest = rest.dropFirst(4 + n)
        }
        if let list = post.access { group.access = Dictionary(uniqueKeysWithValues: list.split(separator: ",").map { (String($0.dropFirst(2)), $0.first!) }) }
        return (200, Data())
    }
}

actor FakePost: Mailbox {
    struct Down: Error {}
    private(set) var letters: [Place: Data] = [:]
    private var down = false
    func set(down: Bool) { self.down = down }
    func put(_ letter: Data, at place: Place) throws {
        if down { throw Down() }
        letters[place] = letter
    }
    func take(at place: Place) throws -> Data? {
        if down { throw Down() }
        return letters[place]
    }
    func remove(at place: Place) throws { letters[place] = nil }
}
