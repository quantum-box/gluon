import SwiftUI
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// The time on the wall, for the names of the backups.
final class FakeTime: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { value.withLock { $0 } }
    func advance(days: Double) { value.withLock { $0 += days * 24 * 60 * 60 } }
}

@MainActor final class OnDisk { var last: [String: Any] = [:] }

/// Backups that the agent makes on its own.
@MainActor final class KeeperTests: RigCase {
    private let time = FakeTime()
    private let stored = OnDisk()
    private var aside: URL { root.appendingPathExtension("backups") }
    private var chosen: URL { root.appendingPathExtension("chosen") }

    override func tearDown() async throws {
        try await super.tearDown()
        for f in [aside, chosen] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.path)
            try? FileManager.default.removeItem(at: f)
        }
    }

    private func start() async -> AppModel {
        rig?.engine.end()
        let keeper = Keeper(usual: aside, stored: stored.last) { [stored] in stored.last = $0 }
        rig = Rig(root, time: { [time] in time.now }, keeper: keeper)
        let m = AppModel(rig.transport())
        m.readingTime = .zero
        await m.start()
        return m
    }
    private func filled() async throws -> AppModel {
        let m = await start()
        try await m.create(password: password)
        try await m.add(.login, login("one"), request: UUID())
        return m
    }
    private func files(_ folder: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (folder ?? aside).path)) ?? []).sorted()
    }
    private func advance(_ d: Duration) {
        rig.clock.advance(d)
        time.advance(days: d / .seconds(24 * 60 * 60))
    }
    private func pass(_ d: Duration) {
        // In steps, or it looks as if the Mac had slept.
        var left = d
        while left > .zero {
            let step = min(left, .seconds(50))
            advance(step)
            left -= step
            rig.agent.check()
        }
    }
    /// While the agent goes on looking every few seconds.
    private func inTime(line: UInt = #line, _ yes: () -> Bool) async {
        await eventually(line: line) {
            advance(.seconds(5))
            rig.agent.check()
            return yes()
        }
    }
    /// Until the agent has asked the vault once more and done nothing.
    private func quiet() async {
        let before = rig.engine.count(.state)
        await eventually { [rig] in
            rig!.agent.check()
            return rig!.engine.count(.state) > before + 1
        }
    }

    func testFirstBackupNeedsNobodyAndHoldsEverything() async throws {
        let m = try await filled()
        XCTAssertNil(m.backups?.last)
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        XCTAssertEqual(m.backups?.items, 1)
        XCTAssertEqual(m.backups?.needsAttention, false)
        XCTAssertEqual(m.backups?.isUsual, true)
        let file = try XCTUnwrap(files().first)
        XCTAssertEqual(files().count, 1)
        XCTAssertTrue(file.hasPrefix("Gluon-auto-") && file.hasSuffix(".gluonbackup"))
        let report = try await m.verifyBackup(aside.appending(path: file), .password(password))
        XCTAssertEqual(report.items, 1)
        XCTAssertTrue(rig.touch.texts.isEmpty, "nobody was asked")
        let mode = try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func testAnEmptyVaultNeedsNone() async throws {
        let m = await start()
        try await m.create(password: password)
        await quiet()
        XCTAssertEqual(rig.engine.count(.keepBackup), 0)
        pass(.seconds(11 * 60))
        await m.refreshBackups()
        XCTAssertEqual(m.backups?.isLate, false)
    }

    func testChangesWaitForEachOtherAndForTheHour() async throws {
        let m = try await filled()
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        try await m.add(.login, login("two"), request: UUID())
        pass(.seconds(30 * 60))
        XCTAssertEqual(rig.engine.count(.keepBackup), 1)
        pass(.seconds(31 * 60))
        await inTime { m.backups?.items == 2 }
        XCTAssertEqual(rig.engine.count(.keepBackup), 2)
        XCTAssertEqual(files().count, 1, "one for each day")
        // Nothing has changed since.
        pass(.seconds(2 * 60 * 60))
        await quiet()
        XCTAssertEqual(rig.engine.count(.keepBackup), 2)
    }

    func testWhatWasKeptIsKnownAfterARestart() async throws {
        let m = try await filled()
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        let again = await start()
        try await again.unlock(.password(password))
        await eventually { again.backups?.last != nil }
        XCTAssertEqual(again.backups?.items, 1)
        // After a week in which it could not be opened, it is not yet late.
        time.advance(days: 8)
        await again.refreshBackups()
        XCTAssertEqual(again.backups?.isLate, false)
        rig.engine.failing.withLock { $0[.keepBackup] = .sessionExpired } // is no failure, but no backup either
        pass(.seconds(10 * 60))
        await again.refreshBackups()
        XCTAssertEqual(again.backups?.isLate, true)
        XCTAssertNil(again.backups?.failure)
        XCTAssertEqual(again.backups?.problem, "しばらく作れていません")
    }

    func testAFailureIsShownAndTriedAgain() async throws {
        let m = try await filled()
        rig.engine.failing.withLock { $0[.keepBackup] = .storage }
        rig.agent.check()
        await eventually { m.backups?.failure == .storage }
        XCTAssertEqual(m.backups?.needsAttention, true)
        XCTAssertNil(m.backups?.last)
        rig.engine.failing.withLock { $0[.keepBackup] = nil }
        pass(.seconds(9 * 60))
        XCTAssertEqual(rig.engine.count(.keepBackup), 1)
        pass(.seconds(60))
        await inTime { m.backups?.last != nil }
        XCTAssertNil(m.backups?.failure)
    }

    func testAnotherFolder() async throws {
        let m = try await filled()
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        await assertThrows(.badFolder) { try await m.setBackupFolder(self.chosen) } // not there, and not made
        await assertThrows(.badFolder) { try await m.setBackupFolder(self.root) }
        await assertThrows(.badFolder) { try await m.setBackupFolder(self.root.appending(path: "vault")) }
        XCTAssertEqual(m.backups?.isUsual, true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: chosen.path)
        await assertThrows(.badFolder) { try await m.setBackupFolder(self.chosen) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: chosen.path)
        try await m.setBackupFolder(chosen)
        XCTAssertEqual(m.backups?.isUsual, false)
        XCTAssertNil(m.backups?.last)
        XCTAssertTrue(files(chosen).isEmpty, "the trial file is gone")
        rig.agent.check() // at once, without waiting for the hour
        await eventually { m.backups?.last != nil }
        XCTAssertEqual(files(chosen).count, 1)
        XCTAssertEqual(files().count, 1, "what was there stays")

        // A disk that was pulled out. Nothing is made where it was.
        try FileManager.default.removeItem(at: chosen)
        try await m.add(.login, login("two"), request: UUID())
        pass(.seconds(61 * 60))
        await inTime { m.backups?.failure == .notFound }
        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path))
        XCTAssertEqual(m.phase, .open)
        try await m.setBackupFolder(nil)
        XCTAssertEqual(m.backups?.isUsual, true)
        XCTAssertNil(m.backups?.failure)
        await inTime { m.backups?.items == 2 }
    }

    func testAStuckDiskHoldsUpNothing() async throws {
        let m = try await filled()
        let hold = Hold(rig, .keepBackup)
        rig.agent.check()
        await fulfillment(of: [hold.reached], timeout: 30)
        try await m.add(.login, login("two"), request: UUID())
        await m.locked()
        XCTAssertEqual(m.phase, .locked)
        try await m.unlock(.password(password))
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(m.items.count, 2)
        pass(.seconds(11 * 60))
        await eventually { m.backups?.failure == .storage }
        XCTAssertEqual(rig.engine.count(.keepBackup), 1, "not a second one beside it")
        hold.release()
        // The one that was stuck belongs to a session that is over. The next one is not.
        await inTime { m.backups?.last != nil }
        XCTAssertNil(m.backups?.failure)
        XCTAssertEqual(m.backups?.items, 2)
    }

    /// The old ones open with the old password, so they stay exactly until a new one has been checked.
    func testReplacingTheKeysEndsTheOldBackups() async throws {
        let m = try await filled()
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        let old = try XCTUnwrap(files().first)
        let own = aside.appending(path: "my own.gluonbackup")
        try FileManager.default.copyItem(at: aside.appending(path: old), to: own)
        let code = try await m.prepareRotation(.password(password))
        try await m.rotate(typed: code, newPassword: other)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertTrue(files().contains(old))
        time.advance(days: 1)
        // The code on paper does not show that anybody knows the new password.
        try await m.unlock(.recoveryCode(code))
        await m.refreshBackups()
        XCTAssertNil(m.backups?.last, "none with the new keys")
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        XCTAssertTrue(files().contains(old))
        XCTAssertEqual(files().count, 3)
        await m.locked()
        try await m.unlock(.password(other))
        pass(.seconds(61 * 60))
        await inTime { !files().contains(old) }
        XCTAssertEqual(files().count, 2)
        XCTAssertTrue(files().contains(own.lastPathComponent), "not ours")
        let mine = try XCTUnwrap(files().first { $0.hasPrefix("Gluon-auto-") })
        let report = try await m.verifyBackup(aside.appending(path: mine), .password(other))
        XCTAssertEqual(report.items, 1)
    }

    /// A disk that was not there when the others went. Whoever has the old password can still open what is on it.
    func testOldBackupsThatCouldNotGoAreTold() async throws {
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let away = root.appendingPathExtension("away")
        defer { try? FileManager.default.removeItem(at: away) }
        let m = try await filled()
        try await m.setBackupFolder(chosen)
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        let there = try XCTUnwrap(m.backups?.folder)
        try await m.setBackupFolder(nil)
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        XCTAssertEqual(m.backups?.old, [], "nothing was replaced yet")
        let code = try await m.prepareRotation(.password(password))
        try await m.rotate(typed: code, newPassword: other)
        time.advance(days: 1) // the time is in the names
        try FileManager.default.moveItem(at: chosen, to: away)
        try await m.unlock(.password(other))
        await m.refreshBackups()
        XCTAssertEqual(m.backups?.old.count, 2)
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        XCTAssertEqual(m.backups?.old, [there])
        XCTAssertEqual(files(away).count, 1)
        // Also known after a restart.
        let again = await start()
        try FileManager.default.moveItem(at: away, to: chosen)
        try await again.unlock(.password(other))
        await again.refreshBackups()
        XCTAssertEqual(again.backups?.old, [there])
        await inTime { again.backups?.old == [] }
        XCTAssertEqual(files(chosen), [])
    }

    func testDamageInTheVaultIsNotBlamedOnTheDisk() throws {
        func problem(_ f: Failure) -> String { Backups(folder: "/a", isUsual: true, last: nil, items: 0, failure: f).problem ?? "" }
        XCTAssertTrue(problem(.integrityFailure).contains("読めない項目"))
        XCTAssertFalse(problem(.integrityFailure).contains("保存先"))
        XCTAssertTrue(problem(.storage).contains("保存先"))
    }

    func testWhatIsStoredCanBeAnything() {
        let odd = Keeper.Record(["folder": "relative", "former": [1, "/a"], "old": "/a", "last": "yesterday", "items": -3, "failure": 4_000_000_000])
        XCTAssertEqual(odd, Keeper.Record([:]))
        var r = Keeper.Record([:])
        (r.folder, r.former, r.old, r.last, r.items, r.failure) = ("/a", ["/b"], ["/b"], time.now, 3, .notFound)
        XCTAssertEqual(Keeper.Record(r.stored), r)
    }

    func testTheOwnersTimeIsInTheName() {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(Keeper.name(time, TimeZone(secondsFromGMT: 0)!), "20270115-080000")
        XCTAssertEqual(Keeper.name(time, TimeZone(secondsFromGMT: 9 * 3600)!), "20270115-170000")
    }

    // MARK: Vaults of other versions

    func testATrialVaultLeadsToANewOneAndStays() async throws {
        let (file, backup) = try await lay("trial")
        let before = try Data(contentsOf: file)
        let m = await start()
        XCTAssertEqual(m.phase, .needsRescue)
        XCTAssertEqual(m.refused, .trialFormat)
        await assertThrows(.trialFormat) { _ = try await m.verifyBackup(backup, .password("dummy trial password")) }
        m.begin(.startOver)
        XCTAssertNotNil(m.job)
        try await m.create(password: password, startingOver: true)
        XCTAssertEqual(m.phase, .open)
        XCTAssertNil(m.refused)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
    /// Whoever can write to the file must not get the owner to give up a real vault.
    func testAFileAloneIsNotBelievedToBeATrial() async throws {
        let (file, _) = try await lay("v1")
        var bytes = try Data(contentsOf: file)
        XCTAssertEqual(Array(bytes[60..<64]), [0, 0, 0, 3])
        bytes[63] = 2
        try bytes.write(to: file)
        let m = await start()
        XCTAssertEqual(m.phase, .needsRescue)
        XCTAssertNotEqual(m.refused, .trialFormat)
    }
    func testAVaultOfALaterVersionIsNotTouched() async throws {
        let (file, backup) = try await lay("later")
        let before = try Data(contentsOf: file)
        let m = await start()
        await assertThrows(.unsupportedFormat) { try await m.unlock(.password("dummy vector password")) }
        XCTAssertEqual(m.refused, .unsupportedFormat)
        await assertThrows(.unsupportedFormat) { _ = try await m.verifyBackup(backup, .password("dummy vector password")) }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
}

/// What the owner reads and presses.
@MainActor final class KeeperScreenTests: ScreenCase {
    private func says(_ text: String, _ w: NSWindow) -> Bool { spoken(w.contentView).contains { $0.text.contains(text) } }

    func testAFailureLeadsToTheSettingsAndCanBeTriedAgain() async throws {
        let aside = root.appendingPathExtension("backups")
        defer { try? FileManager.default.removeItem(at: aside) }
        rig = Rig(root, keeper: Keeper(usual: aside))
        let m = AppModel(rig.transport())
        m.readingTime = .zero
        await m.start()
        try await m.create(password: password)
        try await m.add(.login, login("one"), request: UUID())
        rig.engine.failing.withLock { $0[.keepBackup] = .storage }
        rig.agent.check()
        await eventually { m.backups?.failure == .storage }

        var led: [SettingsTab] = []
        let main = try await show(VaultView(model: m, adding: .constant(false), openSettings: { led.append($0) }))
        XCTAssertTrue(says("自動バックアップを作れていません。まだ1つもありません。", main))
        press("設定を見る…", in: main)
        XCTAssertEqual(led, [.backups])

        let w = try await show(SettingsPage(height: 900) { BackupSettings(model: m) }, 900)
        XCTAssertTrue(says("保存先に書けませんでした", w))
        rig.engine.failing.withLock { $0[.keepBackup] = nil }
        press("もう一度試す", in: w)
        await eventually { m.backups?.failure == nil }
        rig.agent.check()
        await eventually { m.backups?.last != nil }
        try await settle()
        await eventually { says("1件", w) }
        XCTAssertFalse(says("保存先に書けませんでした", w))
        XCTAssertFalse(says("まだ残っているかもしれません", w))
        XCTAssertFalse(says("自動バックアップを作れていません", main))
    }

    func testATrialVaultIsNotCalledDamaged() async throws {
        _ = try await lay("trial")
        let m = AppModel(newRig().transport())
        await m.start()
        let w = try await whole(m)
        XCTAssertTrue(says("試作版の保管庫です", w))
        XCTAssertFalse(says("中身を調べる", w))
        press("新しく始める…", in: w)
        try await settle()
        XCTAssertEqual(m.job?.kind, .startOver)
    }
}
