import Foundation
import GluonCore
import Network
import Security
import Synchronization

/// A name with a certificate that only these tests trust. Its key lives in memory and in the test's folder.
struct DummyIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let certificate: SecCertificate

    init(for name: String, in root: URL, expired: Bool = false) throws {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            [req]
            distinguished_name=n
            prompt=no
            [n]
            CN=dummy
            [ca]
            default_ca=c
            [c]
            database=list
            serial=serial
            new_certs_dir=.
            default_md=sha256
            policy=p
            x509_extensions=x
            [p]
            commonName=supplied
            [x]
            subjectAltName=DNS:\(name)
            extendedKeyUsage=serverAuth
            """.utf8).write(to: folder.appending(path: "conf"))
        try Data().write(to: folder.appending(path: "list"))
        try Data("01".utf8).write(to: folder.appending(path: "serial"))
        let f = DateFormatter()
        (f.locale, f.timeZone, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), .gmt, "yyMMddHHmmss'Z'")
        let (from, to) = (f.string(from: .now - 10 * 86400), f.string(from: .now + (expired ? -1 : 20) * 86400))
        for arguments in [
            "genrsa -out key 2048", "req -new -key key -config conf -out wish",
            "ca -batch -notext -selfsign -config conf -keyfile key -in wish -startdate \(from) -enddate \(to) -out cert",
            "pkcs12 -export -inkey key -in cert -passout pass:x -out p12",
        ] {
            let p = Process()
            (p.executableURL, p.arguments, p.currentDirectoryURL) = (URL(filePath: "/usr/bin/openssl"), arguments.components(separatedBy: " "), folder)
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        }
        var items: CFArray?
        // In memory: nobody's keychain is touched.
        let options = [kSecImportExportPassphrase: "x", kSecImportToMemoryOnly: true] as CFDictionary
        let status = SecPKCS12Import(try Data(contentsOf: folder.appending(path: "p12")) as CFData, options, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first, let found = first[kSecImportItemIdentity as String] else { throw NSError(domain: "p12", code: Int(status)) }
        identity = found as! SecIdentity
        var c: SecCertificate?
        SecIdentityCopyCertificate(identity, &c)
        certificate = c!
    }
}

/// A server on this Mac that speaks real TLS, behind a relay that finds it under any name: no name of the
/// internet may lead to this Mac, and no rule may name an address.
final class TLSServer: Sendable {
    struct Request: Equatable, Sendable {
        /// The first line, then the headers, byte for byte.
        let head: [String]
        let body: Data
        func header(_ name: String) -> [String] {
            head.dropFirst().filter { $0.lowercased().hasPrefix(name.lowercased() + ":") }.map { String($0.dropFirst(name.count + 2)) }
        }
    }
    typealias Act = @Sendable (Request, NWConnection) -> Void

    private let tls: NWListener, relay: NWListener
    private let queue = DispatchQueue(label: "server")
    private let seen = Mutex<[Request]>([]), asked = Mutex<[String]>([]), act: Mutex<Act>
    private let lines = Mutex<[NWConnection]>([])
    var requests: [Request] { seen.withLock { $0 } }
    /// The names and ports that the relay was asked for.
    var places: [String] { asked.withLock { $0 } }

    /// `resuming`: whoever comes back may go on with the encryption of last time, without looking at the
    /// certificate again. Apple's own server only does so with TLS 1.2.
    init(_ who: DummyIdentity, resuming: Bool = false) async throws {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(options.securityProtocolOptions, sec_identity_create(who.identity)!)
        if resuming {
            sec_protocol_options_set_tls_resumption_enabled(options.securityProtocolOptions, true)
            sec_protocol_options_set_tls_tickets_enabled(options.securityProtocolOptions, true)
            sec_protocol_options_set_max_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        }
        tls = try NWListener(using: Self.local(NWParameters(tls: options)))
        relay = try NWListener(using: Self.local(.tcp))
        act = Mutex(Self.answer("200 OK", body: "hello"))
        tls.newConnectionHandler = { [weak self] in self?.serve($0) }
        relay.newConnectionHandler = { [weak self] in self?.pass($0) }
        for l in [tls, relay] {
            await withCheckedContinuation { c in
                l.stateUpdateHandler = { if case .ready = $0 { c.resume() } }
                l.start(queue: queue)
            }
        }
    }
    private static func local(_ p: NWParameters) -> NWParameters {
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        return p
    }
    /// Sends every connection here. Whoever answers must still prove the name that was asked for.
    var way: @Sendable (URLSessionConfiguration) -> Void {
        let port = relay.port!
        return {
            $0.connectionProxyDictionary = nil // as shipped, it stops every proxy
            $0.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))]
        }
    }
    func answers(_ a: @escaping Act) { act.withLock { $0 = a } }
    func answers(_ status: String, _ headers: [String] = [], body: String = "") { answers(Self.answer(status, headers, body: body)) }
    static func answer(_ status: String, _ headers: [String] = [], body: String) -> Act {
        let text = (["HTTP/1.1 \(status)", "Content-Length: \(body.utf8.count)", "Connection: close"] + headers + ["", body]).joined(separator: "\r\n")
        return { _, c in c.send(content: Data(text.utf8), isComplete: true, completion: .contentProcessed { _ in }) }
    }
    func stop() {
        tls.cancel()
        relay.cancel()
        for c in lines.withLock({ $0 }) { c.cancel() }
    }

    private func start(_ c: NWConnection) {
        lines.withLock { $0.append(c) }
        c.start(queue: queue)
    }
    private func head(_ c: NWConnection, _ got: Data = Data(), _ done: @escaping @Sendable ([String], Data) -> Void) {
        if let end = got.range(of: Data("\r\n\r\n".utf8)) {
            return done(String(decoding: got[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n"), Data(got[end.upperBound...]))
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] more, _, _, _ in
            if let more { self?.head(c, got + more, done) }
        }
    }
    private func serve(_ c: NWConnection) {
        start(c)
        head(c) { [weak self] head, rest in
            let size = Request(head: head, body: Data()).header("Content-Length").first.flatMap { Int($0) } ?? 0
            self?.body(c, rest, size) { [weak self] in
                let r = Request(head: head, body: $0)
                self?.seen.withLock { $0.append(r) }
                self?.act.withLock { $0 }(r, c)
            }
        }
    }
    private func body(_ c: NWConnection, _ got: Data, _ size: Int, _ done: @escaping @Sendable (Data) -> Void) {
        if got.count >= size { return done(got) }
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] more, _, _, _ in
            if let more { self?.body(c, got + more, size, done) }
        }
    }
    private func pass(_ c: NWConnection) {
        start(c)
        head(c) { [weak self] head, _ in
            guard let self else { return }
            asked.withLock { $0.append(head[0]) }
            join(c)
        }
    }
    /// macOS sometimes picks a port that is still in use, and then the same one again and again. Such a
    /// connection would wait forever, so every further try picks a port of its own.
    private func join(_ c: NWConnection, from port: NWEndpoint.Port = .any) {
        let way = NWParameters.tcp
        if port != .any { way.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port) }
        let on = NWConnection(host: "127.0.0.1", port: tls.port!, using: way)
        let again = { @Sendable [weak self] in
            on.cancel()
            self?.queue.asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.join(c, from: .init(rawValue: .random(in: 49152...65535))!) }
        }
        queue.asyncAfter(deadline: .now() + 2) { if on.state == .preparing { again() } } // nobody would tell us
        on.stateUpdateHandler = { [weak on] state in
            guard let on else { return }
            switch state {
            case .waiting: again()
            case .ready:
                c.send(content: Data("HTTP/1.1 200 OK\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                Self.pump(c, on)
                Self.pump(on, c)
            default: break
            }
        }
        start(on)
    }
    private static func pump(_ from: NWConnection, _ to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, end, error in
            if end || error != nil {
                return to.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in if error != nil { to.cancel() } })
            }
            to.send(content: data, completion: .contentProcessed { e in e == nil ? pump(from, to) : from.cancel() })
        }
    }
}
