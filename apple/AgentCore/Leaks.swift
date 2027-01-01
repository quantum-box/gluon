import Foundation
import GluonCore

// Passwords that are in known leaks. Also on the phone. See docs/adr/0013-leaked-passwords.md.

package protocol LeakAsking: Sendable {
    /// What the service says about all passwords whose fingerprint begins with these five digits.
    func answer(_ prefix: String) async throws -> String
}

/// Have I Been Pwned. It learns five digits, which about a thousand leaked passwords share, and our address. No site,
/// no user name, no cookie.
package struct PwnedPasswords: LeakAsking {
    private static let most = 1024 * 1024
    private let session: URLSession

    package init(_ c: URLSessionConfiguration = .ephemeral) {
        (c.timeoutIntervalForRequest, c.timeoutIntervalForResource) = (15, 30)
        (c.httpShouldSetCookies, c.httpCookieAcceptPolicy, c.urlCache, c.requestCachePolicy) = (false, .never, nil, .reloadIgnoringLocalCacheData)
        (c.urlCredentialStorage, c.tlsMinimumSupportedProtocolVersion) = (nil, .TLSv12)
        // The length of an answer would tell which one it was, so the service fills it up.
        c.httpAdditionalHeaders = ["Accept-Language": "en", "User-Agent": "Gluon", "Add-Padding": "true"]
        session = URLSession(configuration: c, delegate: NoDetours(), delegateQueue: nil)
    }

    package func answer(_ prefix: String) async throws -> String {
        guard prefix.utf8.count == 5, prefix.utf8.allSatisfy({ 48...57 ~= $0 || 65...70 ~= $0 }), let url = URL(string: "https://api.pwnedpasswords.com/range/\(prefix)") else { throw Failure.badRequest }
        let (data, answer) = try await session.data(from: url)
        guard (answer as? HTTPURLResponse)?.statusCode == 200, data.count <= Self.most, let text = String(data: data, encoding: .utf8) else { throw Failure.leaksUnreachable }
        return text
    }

    private final class NoDetours: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }
}

/// Asks only when it is told to, and about the same password once a day at most.
@MainActor package final class Leaks {
    private struct Known: Codable {
        let found: Bool
        let at: Date
    }
    static let good: TimeInterval = 24 * 60 * 60
    static let together = 6

    private let service: any LeakAsking
    private let time: @Sendable () -> Date
    private let keep: (Data) -> Void
    /// By the item and its revision, because a change may bring another password.
    private var known: [String: Known]
    private var running: Task<[Data], any Error>?

    /// `stored` is for an app that does not stay. It says of sealed items only which ones to look at.
    package init(_ service: any LeakAsking, time: @escaping @Sendable () -> Date = { Date() }, stored: Data? = nil, keep: @escaping (Data) -> Void = { _ in }) {
        (self.service, self.time, self.keep) = (service, time, keep)
        known = stored.flatMap { try? JSONDecoder().decode([String: Known].self, from: $0) } ?? [:]
    }

    /// The items whose password was leaked. `ask` goes to the open vault, and fails once it is locked.
    package func find(_ ask: @escaping @MainActor (Op, [Value]) async throws -> Data) async throws -> [Data] {
        if let running { return try await running.value }
        let task = Task { try await look(ask) }
        running = task
        defer { running = nil }
        return try await task.value
    }

    private func look(_ ask: @MainActor (Op, [Value]) async throws -> Data) async throws -> [Data] {
        struct One { let item: Data, revision: Data, prefix: String; var key: String { (item + revision).map { String(format: "%02x", $0) }.joined() } }
        var list = try Parts(try await ask(.leakPrefixes, []).withUnsafeBytes { try Value(reading: $0) }), all = [One]()
        while !list.isEmpty {
            var p = try Parts(try list.next(), 3)
            all.append(One(item: try p.bytes(), revision: try p.bytes(), prefix: try p.text()))
        }
        let keys = Set(all.map(\.key)), now = time()
        known = known.filter { keys.contains($0.key) && abs(now.timeIntervalSince($0.value.at)) < Self.good }
        // In no order that says anything.
        var open = Dictionary(grouping: all.filter { known[$0.key] == nil }, by: \.prefix).shuffled()[...]
        defer { if let d = try? JSONEncoder().encode(known) { keep(d) } }
        while !open.isEmpty {
            let some = open.prefix(Self.together)
            open = open.dropFirst(Self.together)
            let answers = try await withThrowingTaskGroup(of: (String, String).self) { [service] group in
                for (prefix, _) in some { group.addTask { (prefix, try await service.answer(prefix)) } }
                var all = [String: String]()
                do { for try await (prefix, text) in group { all[prefix] = text } } catch is CancellationError { throw CancellationError() } catch { throw Failure.leaksUnreachable }
                return all
            }
            for (prefix, items) in some {
                for i in items {
                    do {
                        var p = try Parts(try await ask(.leakCount, [.bytes(i.item), .bytes(i.revision), .text(answers[prefix] ?? "")]).withUnsafeBytes { try Value(reading: $0) }, 1)
                        known[i.key] = Known(found: try p.number() > 0, at: now)
                    } catch Failure.badRequest { throw Failure.leaksUnreachable } catch Failure.revisionConflict, Failure.notFound {} // changed meanwhile, so it comes again
                }
            }
        }
        return all.filter { known[$0.key]?.found == true }.map(\.item)
    }
}
