import Foundation
import GluonCore

/// Has the vault write a backup from time to time, without the owner. Only decides when and where: what is
/// written, how it is checked and which old files go is up to the vault. Everything that touches a disk or
/// waits for macOS's own question about a folder is on a thread of its own, so neither locking nor opening
/// ever waits for it.
@MainActor package final class Keeper {
    /// Between two backups, if something has changed. The vault keeps only the latest of each day.
    static let every = Duration.seconds(60 * 60)
    /// After one that failed.
    static let again = Duration.seconds(10 * 60)
    /// Several changes in a row become one backup.
    static let settle = Duration.seconds(60)
    /// Later than this, a disk that does not answer counts as a failure.
    static let patience = Duration.seconds(10 * 60)
    static let late: TimeInterval = 7 * 24 * 60 * 60
    nonisolated private static let formerMax = 15

    /// Kept on the disk, where any program of the owner's can change it. What makes no sense is ignored, and
    /// a backup in the wrong place is still encrypted.
    struct Record: Equatable {
        var folder: String?
        /// Where backups from before a replacement of the keys may still be.
        var former: [String] = []
        /// Those of the folders in which there may really be some, since the last replacement.
        var old: [String] = []
        var last: Date?
        var items = 0
        var failure: Failure?

        init(_ stored: [String: Any]) {
            folder = (stored["folder"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
            func folders(_ name: String, _ most: Int) -> [String] { Array((stored[name] as? [String] ?? []).filter { $0.hasPrefix("/") }.prefix(most)) }
            former = folders("former", formerMax)
            old = folders("old", formerMax + 1)
            last = stored["last"] as? Date
            items = max(0, stored["items"] as? Int ?? 0)
            failure = (stored["failure"] as? Int).flatMap { Failure(rawValue: Int32(clamping: $0)) }
        }
        var stored: [String: Any] {
            var all: [String: Any] = ["former": former, "old": old, "items": items]
            all["folder"] = folder
            all["last"] = last
            all["failure"] = failure.map { Int($0.rawValue) }
            return all
        }
    }

    private let usual: String
    private let keep: @MainActor ([String: Any]) -> Void
    private var record: Record { didSet { if record != oldValue { keep(record.stored) } } }
    /// Something is different on the screen.
    var changed: @MainActor () -> Void = {}

    private var tried: ContinuousClock.Instant?
    /// Set while one is being written.
    private var began: ContinuousClock.Instant?
    /// Counts attempts. The result of one that was given up means nothing any more.
    private var attempt = 0
    private var looking = false
    private var session: UInt64?
    /// The latest change that was seen in this session, and when. No time: it was there at the start.
    private var seen: (change: UInt64, at: ContinuousClock.Instant?)?
    /// The change up to which the last backup goes.
    private var held: UInt64?
    /// There is something to keep, and no backup of it yet.
    private var missing = false

    /// `usual` is where backups go until the owner says otherwise. It is made if it is not there.
    package init(usual: URL, stored: [String: Any] = [:], keep: @escaping @MainActor ([String: Any]) -> Void = { _ in }) {
        (self.usual, self.keep, record) = (Self.path(usual), keep, Record(stored))
    }

    private static func path(_ u: URL) -> String { u.standardizedFileURL.path(percentEncoded: false).trimmed }
    private var folder: String { record.folder ?? usual }

    func state(openFor: Duration?, _ now: Date) -> Backups {
        let old = record.last.map { now.timeIntervalSince($0) > Self.late } ?? missing
        return Backups(
            folder: folder, isUsual: record.folder == nil, last: record.last, items: record.items, failure: record.failure,
            isLate: old && openFor.map { $0 >= Self.patience } == true, old: record.old)
    }

    /// Another vault, or the same with other keys, has no backup yet. Those of another vault are not looked for.
    func startAfresh(sameVault: Bool = false) {
        var new = record
        (new.last, new.items, new.failure, new.old) = (nil, 0, nil, sameVault ? everywhere : [])
        record = new
        forget()
    }
    /// Nobody knows whether the keys were replaced.
    func mayHaveOld() { record.old = everywhere }
    private var everywhere: [String] { [folder] + record.former.filter { $0 != folder } }
    private func forget() {
        attempt += 1
        (tried, began, seen, held, missing) = (nil, nil, nil, nil, false)
    }

    /// Often, while the vault is open. `proven`: this session was opened by the password, so old backups that
    /// need another one may go.
    func tend(_ direct: Direct, _ session: UInt64, proven: Bool, now: ContinuousClock.Instant, _ time: @escaping @Sendable () -> Date) {
        if self.session != session { (self.session, seen, held) = (session, nil, nil) }
        if let began {
            if now - began >= Self.patience, record.failure == nil { fail(.storage) }
            return
        }
        let wait = record.failure == nil ? Self.every : Self.again
        guard !looking, tried.map({ now - $0 >= wait }) ?? true else { return }
        looking = true
        Task {
            let state = try? await background { try Message(try direct.call(.state, .of(.number(session)))) }
            looking = false
            guard let state, let change = try? state.number(1), let items = try? state.number(2), self.session == session, began == nil else { return }
            guard items > 0 || record.last != nil else { return }
            missing = record.last == nil
            guard isDue(change, now), change != held else { return }
            await write(direct, session, proven, change, now, time)
        }
    }

    private func isDue(_ change: UInt64, _ now: ContinuousClock.Instant) -> Bool {
        guard let last = seen else {
            seen = (change, nil)
            return true
        }
        if last.change != change { seen = (change, now) }
        return seen?.at.map { now - $0 >= Self.settle } ?? true
    }

    private func write(_ direct: Direct, _ session: UInt64, _ proven: Bool, _ change: UInt64, _ now: ContinuousClock.Instant, _ time: @Sendable () -> Date) async {
        attempt += 1
        (tried, began) = (now, now)
        let (mine, folder, makes) = (attempt, folder, record.folder == nil)
        let former = record.former
        let request = Message.of(
            .number(session), .text(folder), .text(Self.name(time())), .number(UInt64(Backups.days)), .flag(proven), .list(former.map(Value.text)))
        let result: Result<(items: Int, old: [UInt64]), any Error>
        do {
            result = .success(try await background {
                if makes { try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                let reply = try Message(try direct.call(.keepBackup, request))
                let old = try reply.list(2)
                return (Int(clamping: try reply.number(1)), try (0..<old.count).map { try old.number($0) })
            })
        } catch { result = .failure(error) }
        guard mine == attempt else { return }
        began = nil
        switch result {
        case .success(let (items, old)):
            (held, missing) = (change, false)
            var new = record
            (new.last, new.items, new.failure) = (time(), items, nil)
            // 0: none is left there. 1: there is one. 2: it could not be looked at, so nothing new is known.
            for (folder, told) in zip([folder] + former, old) where told != 2 {
                new.old.removeAll { $0 == folder }
                if told == 1 { new.old.append(folder) }
            }
            record = new
            changed()
        case .failure(let e):
            switch e as? Failure {
            // The vault was locked or changed meanwhile. That is nobody's fault, and there is a next time.
            case .sessionExpired, .revisionConflict: tried = nil
            case let f: fail(f ?? .storage)
            }
        }
    }

    private func fail(_ f: Failure) {
        record.failure = f
        changed()
    }

    /// The owner's time, as the vault wants it for a name.
    static func name(_ time: Date, _ zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: time)
        return String(format: "%04d%02d%02d-%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// The owner's choice, or the usual folder if it is empty. Tried out at once: if macOS asks about it, that
    /// is while the owner is there. The backups in the folder of before stay.
    func use(_ chosen: String, vault: URL) async throws {
        let (usual, vault) = (usual, vault)
        let new = try await background { () throws -> String? in
            guard !chosen.isEmpty else { return nil }
            guard chosen.hasPrefix("/") else { throw Failure.badFolder }
            let path = Self.real(chosen)
            if path == Self.real(usual) { return nil }
            guard !(path + "/").hasPrefix(Self.real(vault.path(percentEncoded: false)) + "/") else { throw Failure.badFolder }
            let probe = path + "/Gluon-\(UUID().uuidString).test"
            let fd = Foundation.open(probe, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.badFolder }
            close(fd)
            unlink(probe)
            return path
        }
        let before = folder
        var next = record
        next.folder = new
        let after = new ?? usual
        if after != before {
            next.former = Array(([before] + record.former).reduce(into: []) { if $1 != after, !$0.contains($1) { $0.append($1) } }.prefix(Self.formerMax))
            (next.last, next.items) = (nil, 0)
        }
        next.failure = nil
        record = next
        forget()
    }
    private nonisolated static func real(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().path(percentEncoded: false).trimmed }
}

private extension String {
    /// Folders are compared by name.
    var trimmed: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
