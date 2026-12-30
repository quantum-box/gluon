import Foundation
import GluonCore
import Network

/// Takes one request to one server and brings the answer back. Decides nothing about where to: the vault
/// has judged the address, and it is used letter by letter. Every request has a session of its own, which
/// knows no cookies, stored passwords or earlier answers and leaves none behind.
package struct Courier: Sendable {
    /// What the vault handed out.
    struct Parcel: Sendable {
        let request: URLRequest
        /// None of them may come back.
        let secrets: [String]

        /// To a server of ours.
        init(_ r: URLRequest, method: String, body: Data) { (request, secrets) = (Self.filled(r, method, body), []) }

        init(_ allowed: Value, method: String, body: Data) throws {
            var p = try Parts(allowed, 3)
            let address = try p.text()
            // Foundation must not have repaired anything.
            guard let url = URL(string: address, encodingInvalidCharacters: false), url.absoluteString == address else { throw Failure.badRequest }
            var r = Self.filled(URLRequest(url: url), method, body)
            for h in try p.each(parts: 2, { (try $0.text(), try $0.text()) }) { r.setValue(h.1, forHTTPHeaderField: h.0) }
            (request, secrets) = (r, try p.texts())
        }

        private static func filled(_ request: URLRequest, _ method: String, _ body: Data) -> URLRequest {
            var r = request
            r.httpMethod = method
            if method != "GET" {
                // A stream cannot be sent again without asking us. Foundation lets no GET have one.
                r.httpBodyStream = InputStream(data: body)
                r.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
            }
            if !body.isEmpty { r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") } // or Foundation calls it a form
            return r
        }
    }
    struct Answer: Sendable {
        let status: Int
        let headers: [CLIClient.Header]
        let body: Data
        /// All that the caller would get, to be searched for secrets.
        var texts: [Data] { headers.flatMap { [Data($0.name.utf8), Data($0.value.utf8)] } + [body] }
    }

    struct Trip: Sendable {
        let result: Result<Answer, any Error>
        /// How often macOS has sent the request. More than once only for a GET, see `Guide`.
        let sent: Int
    }

    static let answerMax = 4 * 1024 * 1024

    private let limit: Double
    private let anchors: [SecCertificate]
    private let change: @Sendable (URLSessionConfiguration) -> Void

    /// The whole request, with its answer, may take `limit` seconds. Only tests give the other two: whom to
    /// trust instead of macOS's list, and how to reach a server that no name leads to. A certificate is always
    /// checked in full, also with other anchors.
    package init(limit: Double = 60, anchors: [SecCertificate] = [], _ change: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }) {
        (self.limit, self.anchors, self.change) = (limit, anchors, change)
    }

    var configuration: URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        (c.httpCookieStorage, c.urlCache, c.urlCredentialStorage) = (nil, nil, nil)
        (c.httpShouldSetCookies, c.httpCookieAcceptPolicy, c.requestCachePolicy) = (false, .never, .reloadIgnoringLocalAndRemoteCacheData)
        c.connectionProxyDictionary = [:] // nil would mean those of the Mac
        c.tlsMinimumSupportedProtocolVersion = .TLSv12
        (c.timeoutIntervalForRequest, c.timeoutIntervalForResource) = (min(30, limit), limit)
        c.waitsForConnectivity = false
        // A packed answer could hide the secret. The language is nobody's business.
        c.httpAdditionalHeaders = ["Accept-Encoding": "identity", "Accept-Language": "en", "User-Agent": "Gluon"]
        return c
    }

    /// Ends at once when its task is cancelled.
    func send(_ p: Parcel) async -> Trip {
        let c = configuration
        change(c)
        let guide = Guide(anchors)
        let session = URLSession(configuration: c, delegate: guide, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: p.request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                guide.start($0)
                task.resume()
            }
        } onCancel: { task.cancel() }
    }
}

/// Called on one queue of its session.
private final class Guide: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let anchors: [SecCertificate]
    private var waiting: CheckedContinuation<Courier.Trip, Never>?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var refused: Failure?
    /// Its text cannot be had, only its status and headers.
    private var unpaid = false
    /// How often a server has shown its certificate.
    private var shown = 0
    private var sent = 1

    init(_ anchors: [SecCertificate]) { self.anchors = anchors }
    func start(_ c: CheckedContinuation<Courier.Trip, Never>) { waiting = c }

    func urlSession(_ s: URLSession, task: URLSessionTask, didReceive c: URLAuthenticationChallenge, completionHandler done: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch c.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust: break
        case NSURLAuthenticationMethodClientCertificate: return done(.useCredential, nil) // we have none, and say so
        default:
            // The server wants another password. Any other end of this makes Foundation send everything again.
            (response, unpaid) = (c.failureResponse as? HTTPURLResponse, true)
            return done(.cancelAuthenticationChallenge, nil)
        }
        // If a server hangs up without an answer, macOS sends a GET again and again. A new connection to
        // that end stops here, unless it goes on with the encryption of the one before: then nobody asks us.
        shown += 1
        guard shown == 1 else { return done(.cancelAuthenticationChallenge, nil) }
        guard !anchors.isEmpty else { return done(.performDefaultHandling, nil) }
        guard let trust = c.protectionSpace.serverTrust, SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { return done(.cancelAuthenticationChallenge, nil) }
        done(.useCredential, URLCredential(trust: trust))
    }

    /// The body is wanted once more, so the request would be sent once more.
    func urlSession(_ s: URLSession, task: URLSessionTask, needNewBodyStream done: @escaping (InputStream?) -> Void) {
        task.cancel()
        done(nil)
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didFinishCollecting m: URLSessionTaskMetrics) {
        sent = m.transactionMetrics.count { $0.requestStartDate != nil }
    }

    /// The rule names one server. The caller may look at the new address and ask again.
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest, completionHandler done: @escaping (URLRequest?) -> Void) {
        done(nil)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive r: URLResponse, completionHandler done: @escaping (URLSession.ResponseDisposition) -> Void) {
        response = r as? HTTPURLResponse
        // We asked for none, and cannot look into every kind.
        let packed = response?.value(forHTTPHeaderField: "Content-Encoding") ?? "identity"
        if packed.lowercased() != "identity" { refused = .answerWithheld }
        done(refused == nil ? .allow : .cancel)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard body.count + data.count <= Courier.answerMax else {
            (refused, body) = (.noAnswer, Data())
            return dataTask.cancel()
        }
        if refused == nil { body.append(data) }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        waiting?.resume(returning: .init(result: Result { try answer(error) }, sent: sent))
        waiting = nil
    }

    private func answer(_ error: (any Error)?) throws -> Courier.Answer {
        if let error = refused ?? (unpaid ? nil : error) { throw error }
        guard let response else { throw Failure.noAnswer }
        // A cookie would let the caller go on without us.
        let headers = response.allHeaderFields.compactMap { name, value -> CLIClient.Header? in
            guard let name = name as? String, let value = value as? String, !name.lowercased().hasPrefix("set-cookie") else { return nil }
            return .init(name: name, value: value)
        }
        return .init(status: response.statusCode, headers: headers.sorted { $0.name < $1.name }, body: body)
    }
}
