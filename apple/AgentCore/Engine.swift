import Foundation
import GluonCore
import GluonFFI

/// The vault itself. Calls block.
package protocol VaultEngine: Sendable {
    func call(_ handle: UInt64, _ op: Op, _ request: Message) throws -> Data
}

package struct RustVault: VaultEngine {
    package init() {}

    package func call(_ handle: UInt64, _ op: Op, _ request: Message) throws -> Data {
        var out = GlBuf(ptr: nil, len: 0)
        let b = request.bytes
        let code = gl_call(handle, op.rawValue, b.baseAddress?.assumingMemoryBound(to: UInt8.self), b.count, &out)
        guard code == 0, let p = out.ptr else {
            gl_buf_free(out)
            throw Failure(rawValue: code) ?? .badRequest
        }
        let reply = out
        // Rust wipes it when the last user lets go.
        return Data(bytesNoCopy: p, count: reply.len, deallocator: .custom { p, n in
            gl_buf_free(GlBuf(ptr: p.assumingMemoryBound(to: UInt8.self), len: n))
        })
    }
}

/// One opened vault. Lets the agent ask in the same words as the app.
struct Direct: VaultTransport {
    let engine: any VaultEngine
    let handle: UInt64

    func call(_ op: Op, _ request: Message) throws -> Data { try engine.call(handle, op, request) }

    func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply {
        guard let op = Op(rawValue: op) else { throw Failure.notAllowed }
        return VaultReply(value: try call(op, try Message(request)).withUnsafeBytes { try Value(reading: $0) })
    }
    func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) {}

    func item(_ session: UInt64, _ id: Data) throws -> Item {
        let client = VaultClient(self), s = VaultClient.Session(number: session)
        if let i = try client.items(s).first(where: { $0.id == id }) { return i }
        // One that was made is in no list of items, but is shown and copied like them.
        guard let m = try client.made(s).first(where: { $0.id == id }) else { throw Failure.notFound }
        return m.item
    }
}
