import Foundation

/// As in vault-service.
package let messageMax = 5 * 1024 * 1024

/// The strict subset the vault speaks: numbers, bytes, text and arrays, each with one encoding.
package enum Value: Equatable, Sendable {
    case number(UInt64)
    case bytes(Data)
    case text(String)
    case list([Value])

    package static func flag(_ on: Bool) -> Value { .number(on ? 1 : 0) }
    package static func maybe(_ v: Value?) -> Value { .list(v.map { [$0] } ?? []) }
}

package struct BadMessage: Error {
    package init() {}
}

extension Value {
    package func write(to out: inout [UInt8]) {
        switch self {
        case .number(let n): Self.head(0, n, &out)
        case .bytes(let b):
            Self.head(2, UInt64(b.count), &out)
            out.append(contentsOf: b)
        case .text(let s):
            Self.head(3, UInt64(s.utf8.count), &out)
            out.append(contentsOf: s.utf8)
        case .list(let l):
            Self.head(4, UInt64(l.count), &out)
            for v in l { v.write(to: &out) }
        }
    }

    /// So that a buffer of this size never grows, which would leave a copy behind.
    package var room: Int {
        switch self {
        case .number: 9
        case .bytes(let b): 9 + b.count
        case .text(let s): 9 + s.utf8.count
        case .list(let l): l.reduce(9) { $0 + $1.room }
        }
    }

    private static func head(_ major: UInt8, _ n: UInt64, _ out: inout [UInt8]) {
        let width = n < 24 ? 0 : n <= 0xff ? 1 : n <= 0xffff ? 2 : n <= 0xffff_ffff ? 4 : 8
        out.append(major << 5 | (width == 0 ? UInt8(n) : [1: 24, 2: 25, 4: 26, 8: 27][width]!))
        for i in (0..<width).reversed() { out.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
    }

    package init(reading b: UnsafeRawBufferPointer) throws {
        var at = 0
        self = try Self.read(b, &at, depth: 0)
        guard at == b.count else { throw BadMessage() }
    }

    private static func read(_ b: UnsafeRawBufferPointer, _ at: inout Int, depth: Int) throws -> Value {
        let (major, count) = try start(b, &at, depth: depth)
        switch major {
        case 0: return .number(count)
        case 2, 3:
            let part = UnsafeRawBufferPointer(rebasing: b[at..<at + Int(count)])
            at += part.count
            if major == 2 { return .bytes(Data(part)) }
            guard let s = String(validating: part, as: UTF8.self) else { throw BadMessage() }
            return .text(s)
        default:
            return .list(try (0..<count).map { _ in try read(b, &at, depth: depth + 1) })
        }
    }

    /// Passes over one value without making a copy of it.
    package static func skip(_ b: UnsafeRawBufferPointer, _ at: inout Int, depth: Int) throws {
        let (major, count) = try start(b, &at, depth: depth)
        switch major {
        case 0: break
        case 2, 3: at += Int(count)
        default: for _ in 0..<count { try skip(b, &at, depth: depth + 1) }
        }
    }

    /// The kind of the next value, and its number or its size, which is checked against what is left.
    package static func start(_ b: UnsafeRawBufferPointer, _ at: inout Int, depth: Int) throws -> (major: UInt8, count: UInt64) {
        guard depth < 8, at < b.count else { throw BadMessage() }
        let first = b[at]
        at += 1
        var n = UInt64(first & 31)
        if n >= 24 {
            guard n <= 27 else { throw BadMessage() }
            let width = 1 << Int(n - 24)
            guard b.count - at >= width else { throw BadMessage() }
            n = b[at..<at + width].reduce(0) { $0 << 8 | UInt64($1) }
            at += width
            guard n >= [1: 24, 2: 0x100, 4: 0x1_0000, 8: 0x1_0000_0000][width]! else { throw BadMessage() }
        }
        switch first >> 5 {
        case 0: break
        // Every element takes at least a byte, so this also bounds the size of a list.
        case 2, 3, 4: guard n <= UInt64(b.count - at) else { throw BadMessage() }
        default: throw BadMessage()
        }
        return (first >> 5, n)
    }
}

/// Takes the parts of a reply in order.
package struct Parts {
    private var rest: ArraySlice<Value>

    package init(_ v: Value, _ count: Int? = nil) throws {
        guard case .list(let l) = v, count == nil || l.count == count else { throw BadMessage() }
        rest = l[...]
    }
    package var isEmpty: Bool { rest.isEmpty }

    package mutating func next() throws -> Value {
        guard let v = rest.popFirst() else { throw BadMessage() }
        return v
    }
    package mutating func number() throws -> UInt64 {
        guard case .number(let n) = try next() else { throw BadMessage() }
        return n
    }
    package mutating func count() throws -> Int {
        guard let n = Int(exactly: try number()) else { throw BadMessage() }
        return n
    }
    package mutating func flag() throws -> Bool {
        switch try number() {
        case 0: false
        case 1: true
        default: throw BadMessage()
        }
    }
    package mutating func bytes() throws -> Data {
        guard case .bytes(let b) = try next() else { throw BadMessage() }
        return b
    }
    package mutating func text() throws -> String {
        guard case .text(let s) = try next() else { throw BadMessage() }
        return s
    }
    package mutating func texts() throws -> [String] {
        guard case .list(let l) = try next() else { throw BadMessage() }
        return try l.map {
            guard case .text(let s) = $0 else { throw BadMessage() }
            return s
        }
    }
    package mutating func counts() throws -> [Int] {
        var p = try Parts(try next()), all: [Int] = []
        while !p.isEmpty { all.append(try p.count()) }
        return all
    }
    package mutating func ids() throws -> [Data] {
        guard case .list(let l) = try next() else { throw BadMessage() }
        return try l.map {
            guard case .bytes(let b) = $0 else { throw BadMessage() }
            return b
        }
    }
    package mutating func each<T>(parts: Int? = nil, _ read: (inout Parts) throws -> T) throws -> [T] {
        guard case .list(let l) = try next() else { throw BadMessage() }
        return try l.map {
            var p = try Parts($0, parts)
            let t = try read(&p)
            guard p.isEmpty else { throw BadMessage() }
            return t
        }
    }
}
