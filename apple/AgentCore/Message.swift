import Foundation
import GluonCore

/// A request, looked at in place: the secrets in it are not copied into text, and it is wiped at the end.
package final class Message: @unchecked Sendable {
    package let bytes: UnsafeRawBufferPointer
    private let parts: [Range<Int>]
    /// Keeps the memory of an inner list alive.
    private let outer: Message?

    package init(_ data: some Collection<UInt8>) throws {
        guard data.count <= messageMax else { throw Failure.resourceLimit }
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: data.count, alignment: 1)
        room.copyBytes(from: data)
        (bytes, outer) = (UnsafeRawBufferPointer(room), nil)
        do { parts = try Self.split(bytes) } catch {
            Self.wipe(bytes)
            throw error
        }
    }

    private init(_ inner: UnsafeRawBufferPointer, of outer: Message) throws {
        (bytes, self.outer, parts) = (inner, outer, try Self.split(inner))
    }

    deinit { if outer == nil { Self.wipe(bytes) } }

    private static func wipe(_ b: UnsafeRawBufferPointer) {
        let m = UnsafeMutableRawBufferPointer(mutating: b)
        memset_s(m.baseAddress, m.count, 0, m.count)
        m.deallocate()
    }

    private static func split(_ b: UnsafeRawBufferPointer) throws -> [Range<Int>] {
        var at = 0
        let (major, count) = try Value.start(b, &at, depth: 0)
        guard major == 4 else { throw BadMessage() }
        let parts = try (0..<count).map { _ in
            let from = at
            try Value.skip(b, &at, depth: 1)
            return from..<at
        }
        guard at == b.count else { throw BadMessage() }
        return parts
    }

    package var count: Int { parts.count }

    private func raw(_ i: Int) throws -> UnsafeRawBufferPointer {
        guard parts.indices.contains(i) else { throw BadMessage() }
        return UnsafeRawBufferPointer(rebasing: bytes[parts[i]])
    }
    package func value(_ i: Int) throws -> Value { try Value(reading: try raw(i)) }
    package func number(_ i: Int) throws -> UInt64 {
        guard case .number(let n) = try value(i) else { throw BadMessage() }
        return n
    }
    package func data(_ i: Int) throws -> Data {
        guard case .bytes(let b) = try value(i) else { throw BadMessage() }
        return b
    }
    package func text(_ i: Int) throws -> String {
        guard case .text(let t) = try value(i) else { throw BadMessage() }
        return t
    }
    package func list(_ i: Int) throws -> Message { try Message(try raw(i), of: self) }

    package func expect(_ n: Int) throws { if count != n { throw BadMessage() } }

    /// The same list with some parts changed or left out.
    package func with(_ new: [Int: Value] = [:], only: Range<Int>? = nil) throws -> Message {
        let kept = only ?? 0..<count
        var out = [UInt8]()
        out.reserveCapacity(bytes.count + new.values.reduce(16) { $0 + $1.room })
        Value.list([]).write(to: &out)
        guard kept.count < 24 else { throw BadMessage() }
        out[0] = 0x80 | UInt8(kept.count)
        for i in kept {
            if let v = new[i] { v.write(to: &out) } else { out.append(contentsOf: try raw(i)) }
        }
        defer { out.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        return try Message(out)
    }

    convenience init(list values: [Value]) throws {
        var out = [UInt8]()
        Value.list(values).write(to: &out)
        try self.init(out)
    }

    package static func of(_ values: Value...) -> Message {
        var out = [UInt8]()
        Value.list(values).write(to: &out)
        return try! Message(out) // our own encoding, and short
    }
}
