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
    private var groups: [String: Group] = [:]
    private(set) var asked = 0
    private var down = false
    func set(down: Bool) { self.down = down }
    var all: Data { groups.values.flatMap(\.messages).reduce(Data(), +) }

    func ask(_ q: SyncQuestion) async throws -> (status: Int, body: Data) {
        asked += 1
        if down { throw Down() }
        var group = groups[q.group] ?? Group()
        defer { groups[q.group] = group }
        let pass = Data(stride(from: 0, to: q.pass.utf8.count, by: 2).map { i in
            let from = q.pass.index(q.pass.startIndex, offsetBy: i)
            return UInt8(q.pass[from..<q.pass.index(from, offsetBy: 2)], radix: 16)!
        })
        let may = group.access[SHA256.hash(data: pass).map { String(format: "%02x", $0) }.joined()]
        if may == nil, !group.access.isEmpty { return (403, Data()) }
        let at = Int(q.at)
        guard let post = q.send else {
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
