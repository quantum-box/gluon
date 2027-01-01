import Foundation
import GluonCore
import GluonPhoneLink

extension Syncer {
    /// Nil if this build knows no sync server. Part of what is signed, as on the Mac.
    static func built() -> Syncer? {
        func server(_ name: String) -> URL? { (Bundle.main.object(forInfoDictionaryKey: name) as? String).flatMap(Pair.relay) }
        guard let sync = server("gluonSync"), let relay = server("gluonRelay") else { return nil }
        return Syncer(SyncServer(sync), RelayMailbox(relay))
    }

    /// Gives the other devices what was just saved, if that takes no longer than somebody would wait. Otherwise the app
    /// does it when it opens next.
    func send(from vault: PhoneVault, within limit: Duration = .seconds(6)) async {
        let session = await vault.current
        guard session != 0 else { return }
        let end = Task {
            try? await Task.sleep(for: limit)
            stop()
        }
        await flush(session, now: .now) { op, values in try await vault.pass(session, op, values) }
        end.cancel()
        stop()
    }
}
