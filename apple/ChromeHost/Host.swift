import Foundation
import GluonCore
import Security

/// One question from our Chrome extension, passed on to the agent.
enum ChromeHost {
    /// What Chrome gives as the first argument.
    static let caller = Edition.chromeExtension

    /// Answers once. A caller who should not be here learns nothing but `refused`.
    static func serve(_ arguments: [String], startedByChrome: () -> Bool, _ client: FillClient, from input: Int32 = STDIN_FILENO, to output: Int32 = STDOUT_FILENO) {
        guard arguments.count == 2, arguments[1] == caller, startedByChrome(), let asked = question(from: input) else {
            return write(PageRequest.refused, to: output)
        }
        let request: PageRequest
        switch asked {
        case .request(let r): request = r
        case .byAnOlderOne: return write(PageRequest.reload, to: output)
        case .byANewerOne: return write(PageRequest.update, to: output)
        }
        // Chrome closes the pipe when the page has gone. It sends nothing else, so any more ends this too.
        Thread.detachNewThread {
            _ = read(input, 1)
            client.cancel() // the agent takes its question back
            _exit(0)
        }
        write(request.answer(client), to: output)
    }

    private static func question(from input: Int32) -> PageRequest.Asked? {
        guard let head = read(input, 4) else { return nil }
        let size = head.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
        guard 1...PageRequest.messageMax ~= size, let body = read(input, size),
              let m = try? JSONDecoder().decode([String: String].self, from: body) else { return nil }
        return PageRequest.read(m)
    }

    /// Makes misuse by another program harder, but proves nothing: one that starts the real Chrome gets past it.
    static func isChrome(_ pid: pid_t) -> Bool {
        var code: SecCode?, rule: SecRequirement?
        return SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess
            && SecRequirementCreateWithString(chrome as CFString, [], &rule) == errSecSuccess
            && code.flatMap { c in rule.map { SecCodeCheckValidity(c, [], $0) } } == errSecSuccess
    }
    /// Google's own rule for Chrome with its Developer ID, without the test versions. The team is Google's.
    static let chrome = """
        identifier "com.google.Chrome" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = EQHXZ8M8AV
        """

    /// Exactly so many bytes, or nil if the input ends before.
    private static func read(_ input: Int32, _ count: Int) -> Data? {
        var data = Data(count: count), at = 0
        while at < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress! + at, count - at) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            at += n
        }
        return data
    }

    private static func write(_ reply: [String: String], to output: Int32) {
        guard let body = try? JSONEncoder().encode(reply) else { return }
        let message = withUnsafeBytes(of: UInt32(body.count)) { Data($0) } + body
        var at = 0
        while at < message.count {
            let n = message.withUnsafeBytes { Darwin.write(output, $0.baseAddress! + at, message.count - at) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return } // Chrome has gone
            at += n
        }
    }
}
