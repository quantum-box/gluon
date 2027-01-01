import Foundation
import GluonCore

/// Our small server, `sync/worker.js`. It keeps what is sealed, in one order. Nothing it says is believed: the
/// vault checks all of it.
package struct SyncServer: SyncServing {
    private static let answerMax = 4 * 1024 * 1024
    private let base: URL
    private let session: URLSession

    package init(_ base: URL) {
        let c = URLSessionConfiguration.ephemeral
        (c.timeoutIntervalForRequest, c.timeoutIntervalForResource) = (30, 60)
        (c.httpShouldSetCookies, c.httpCookieAcceptPolicy, c.urlCache, c.requestCachePolicy) = (false, .never, nil, .reloadIgnoringLocalCacheData)
        (c.urlCredentialStorage, c.tlsMinimumSupportedProtocolVersion) = (nil, .TLSv12)
        c.httpAdditionalHeaders = ["Accept-Encoding": "identity", "Accept-Language": "en", "User-Agent": "Gluon"]
        (self.base, session) = (base, URLSession(configuration: c, delegate: NoDetours(), delegateQueue: nil))
    }

    package func ask(_ q: SyncQuestion) async throws -> (status: Int, body: Data) {
        guard let url = URL(string: "/v1/\(q.group)?at=\(q.at)\(q.more)", relativeTo: base) else { throw Failure.syncUnreachable }
        var r = URLRequest(url: url)
        r.setValue("Bearer \(q.pass)", forHTTPHeaderField: "Authorization")
        if let post = q.send {
            (r.httpMethod, r.httpBody) = ("POST", post.body)
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            if let access = post.access { r.setValue(access, forHTTPHeaderField: "X-Access") }
        }
        return try await answer(to: r)
    }

    /// The vault wrote the path itself.
    package func ask(_ q: KeyQuestion) async throws -> (status: Int, body: Data) {
        guard let url = URL(string: q.path, relativeTo: base) else { throw Failure.syncUnreachable }
        var r = URLRequest(url: url)
        r.httpMethod = q.method
        r.setValue("Bearer \(q.pass)", forHTTPHeaderField: "Authorization")
        if let h = q.header { r.setValue(h.value, forHTTPHeaderField: h.name) }
        if !q.body.isEmpty {
            r.httpBody = q.body
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return try await answer(to: r)
    }

    private func answer(to r: URLRequest) async throws -> (status: Int, body: Data) {
        let (bytes, answer) = try await session.bytes(for: r)
        guard let status = (answer as? HTTPURLResponse)?.statusCode, answer.expectedContentLength <= Self.answerMax else { throw Failure.syncUnreachable }
        var body = [UInt8]()
        body.reserveCapacity(max(0, Int(answer.expectedContentLength)))
        for try await b in bytes { // it could go on for ever
            guard body.count < Self.answerMax else { throw Failure.syncUnreachable }
            body.append(b)
        }
        return (status, Data(body))
    }

    /// What lets this device in is for one server only.
    private final class NoDetours: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }
}
