import XCTest
@testable import GluonCore

final class CborTests: XCTestCase {
    private func read(_ b: [UInt8]) throws -> Value { try b.withUnsafeBytes { try Value(reading: $0) } }
    private func write(_ v: Value) -> [UInt8] {
        var out = [UInt8]()
        v.write(to: &out)
        return out
    }

    func testEveryValueHasTheEncodingTheVaultUses() throws {
        let cases: [(Value, [UInt8])] = [
            (.number(0), [0x00]), (.number(23), [0x17]), (.number(24), [0x18, 24]), (.number(255), [0x18, 0xff]),
            (.number(256), [0x19, 1, 0]), (.number(65536), [0x1a, 0, 1, 0, 0]),
            (.number(1 << 32), [0x1b, 0, 0, 0, 1, 0, 0, 0, 0]), (.number(.max), [0x1b] + Array(repeating: 0xff, count: 8)),
            (.bytes(Data([1, 2])), [0x42, 1, 2]), (.text("é"), [0x62, 0xc3, 0xa9]),
            (.list([.number(1), .list([])]), [0x82, 0x01, 0x80]),
        ]
        for (value, bytes) in cases {
            XCTAssertEqual(write(value), bytes)
            XCTAssertEqual(try read(bytes), value)
            XCTAssertLessThanOrEqual(bytes.count, value.room)
            for n in 0..<bytes.count { XCTAssertThrowsError(try read(Array(bytes[..<n]))) }
            XCTAssertThrowsError(try read(bytes + [0]))
        }
    }

    func testOtherEncodingsAreRefused() {
        let bad: [[UInt8]] = [
            [0x18, 23], [0x19, 0, 255], [0x1a, 0, 0, 255, 255], [0x1b, 0, 0, 0, 0, 255, 255, 255, 255], // longer than needed
            [0x9f, 0xff], [0x1c], [0x20], [0xa0], [0xc0, 0], [0xf6], // endless, reserved, negative, map, tag, null
            [0x62, 0xff, 0xff], // not UTF-8
            [0x9b] + Array(repeating: 0xff, count: 8), [0x5b] + Array(repeating: 0xff, count: 8), // absurd sizes
            Array(repeating: 0x81, count: 100) + [0], // very deep
        ]
        for b in bad { XCTAssertThrowsError(try read(b), "\(b)") }
    }
}
