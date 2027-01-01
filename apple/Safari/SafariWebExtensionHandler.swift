import Foundation
import GluonCore
import SafariServices
import Synchronization

/// Called by Safari for each message of our extension there. Holds no vault and decides nothing: the agent does.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let sent = (context.inputItems.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey] as? [String: String]
        // Used once more, on the one thread that has the answer.
        nonisolated(unsafe) let context = context
        // The agent may wait for the owner, and Safari may have the next message meanwhile.
        Thread.detachNewThread {
            let reply = NSExtensionItem()
            reply.userInfo = [SFExtensionMessageKey: SafariSaver.shared.answer(sent ?? [:])]
            context.completeRequest(returningItems: [reply], completionHandler: nil)
        }
    }
}

/// Passes on what the extension in Safari may ask: whether Gluon is there, to save something, and to fill in a card or an
/// address. Never a login or a code: macOS does that.
final class SafariSaver: Sendable {
    static let shared = SafariSaver { FillClient(as: .safari) }
    private let connect: @Sendable () -> FillClient
    /// By the name that the extension gave each question.
    private let waiting = Mutex([String: FillClient]())

    init(_ connect: @escaping @Sendable () -> FillClient) { self.connect = connect }

    func answer(_ sent: [String: String]) -> [String: String] {
        var m = sent
        guard sent.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= PageRequest.messageMax,
              let call = m.removeValue(forKey: "call") else { return PageRequest.refused }
        if m == ["op": "cancel"] {
            // The page has gone. The agent takes its question back.
            waiting.withLock { $0[call] }?.cancel()
            return [:]
        }
        switch PageRequest.read(m) {
        case .byAnOlderOne: return PageRequest.reload
        case .byANewerOne: return PageRequest.update
        case .request(let r) where r.isForSafari:
            let client = connect()
            guard waiting.withLock({ all in
                guard all[call] == nil else { return false }
                all[call] = client
                return true
            }) else { return PageRequest.refused }
            defer { waiting.withLock { $0[call] = nil } }
            return r.answer(client)
        default: return PageRequest.refused
        }
    }
}
