import Foundation

/// Our small server, `relay/worker.js`. It keeps sealed letters for some minutes and wakes the phone.
package struct RelayMailbox: Mailbox {
    private struct Refused: Error {}
    private static let letterMax = 16 * 1024
    private let relay: URL
    private let session: URLSession

    package init(_ relay: URL, _ c: URLSessionConfiguration = .ephemeral) {
        (c.timeoutIntervalForRequest, c.timeoutIntervalForResource) = (10, 20) // somebody is waiting
        (c.httpShouldSetCookies, c.httpCookieAcceptPolicy, c.urlCache, c.requestCachePolicy) = (false, .never, nil, .reloadIgnoringLocalCacheData)
        (self.relay, session) = (relay, URLSession(configuration: c))
    }

    package func put(_ letter: Data, at place: Place) async throws { _ = try await ask("PUT", place.name, letter) }
    package func take(at place: Place) async throws -> Data? {
        let d = try await ask("GET", place.name)
        return d.isEmpty ? nil : d
    }
    package func remove(at place: Place) async throws { _ = try await ask("DELETE", place.name) }

    /// Which phone to wake when a letter comes to this place. `token` is Apple's name for it.
    package func wake(token: String, at place: Place) async throws {
        _ = try await ask("PUT", "\(place.name)/phone", try JSONEncoder().encode(["kind": "apns", "token": token]))
    }
    package func wakeNoMore(at place: Place) async throws { _ = try await ask("DELETE", "\(place.name)/phone") }

    private func ask(_ method: String, _ path: String, _ body: Data? = nil) async throws -> Data {
        var r = URLRequest(url: relay.appending(path: "v1/\(path)"))
        (r.httpMethod, r.httpBody) = (method, body)
        let (d, answer) = try await session.data(for: r)
        guard let status = (answer as? HTTPURLResponse)?.statusCode, status == 200 || status == 204, d.count <= Self.letterMax else { throw Refused() }
        return status == 200 ? d : Data()
    }
}
