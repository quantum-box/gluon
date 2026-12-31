import PDFKit
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

@MainActor final class JobTests: RigCase {
    private func fresh() async -> AppModel {
        let m = AppModel(newRig().transport())
        m.readingTime = .zero
        await m.start()
        return m
    }
    private func newPassword(_ j: Job, _ text: String = other, line: UInt = #line) async {
        XCTAssertEqual(j.page, .password, line: line)
        j.password = text
        await eventually(line: line) { j.ready }
        await j.next()
    }
    /// Into a file as the window makes it. Returns the code that is in it.
    @discardableResult private func save(_ j: Job, _ name: String = "code.pdf") async -> String {
        let place = root.appending(path: name)
        await j.save(to: place, draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) })
        return (try? Data(contentsOf: place)).flatMap(RecoveryPage.code(in:)) ?? ""
    }
    private func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("pdf") || $0.contains("partial") }.sorted() }

    func testTheFirstRunIsTwoPagesAndEndsInAnOpenVault() async throws {
        let m = await fresh()
        let j = try XCTUnwrap(m.job)
        XCTAssertEqual([j.kind == .firstRun, j.page == .password, j.password.isEmpty], [true, true, true], "nothing is proposed before it is asked for")
        j.password = "password1234"
        await eventually { j.strength != nil }
        XCTAssertFalse(j.ready)
        await j.next()
        XCTAssertEqual(m.phase, .new)
        await newPassword(j)
        XCTAssertEqual([j.page == .save, m.phase == .open, m.lacksCode], [true, true, true])
        XCTAssertEqual(j.password, "", "it is not kept in the field")
        let code = await save(j)
        XCTAssertNil(m.job)
        XCTAssertFalse(m.lacksCode)
        XCTAssertEqual(m.savedCode, root.appending(path: "code.pdf"))
        await m.locked()
        try await m.unlock(.password(other))
        await m.locked()
        try await m.unlock(.recoveryCode(code))
    }

    func testTheCodeCanWaitAndNothingIsLeftBehind() async throws {
        let m = await fresh()
        let j = try XCTUnwrap(m.job)
        await newPassword(j)
        j.later()
        XCTAssertNil(m.job)
        XCTAssertEqual([m.phase == .open, m.lacksCode], [true, true])
        XCTAssertEqual(rig.engine.count(.prepareRecovery), 0)
        XCTAssertNil(m.notice)
    }

    func testSixWordsFillTheFieldOnRequest() async throws {
        let m = await fresh(), j = try XCTUnwrap(m.job)
        await j.suggest()
        let words = j.password
        XCTAssertGreaterThanOrEqual(words.split(separator: "-").count, 6)
        await eventually { j.ready }
        await j.next()
        await m.locked()
        try await m.unlock(.password(words))
    }

    func testARecoveryCodeCountsOnlyWhenItsFileIsThere() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = "wrong"
        await j.next()
        XCTAssertEqual(j.page, .credential)
        XCTAssertEqual(j.entry.text, "", "a wrong password does not stay")
        XCTAssertNotNil(j.problem)
        j.entry.text = password
        await j.next()
        XCTAssertEqual(j.page, .save)

        // A name that is taken, a folder that is not there, a page without the code in it.
        try Data("mine".utf8).write(to: root.appending(path: "taken.pdf"))
        await save(j, "taken.pdf")
        XCTAssertEqual(j.problem?.title, "同じ名前のファイルがあります")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "taken.pdf")), Data("mine".utf8))
        await save(j, "nowhere/code.pdf")
        XCTAssertEqual(j.problem?.title, "保存できませんでした")
        await j.save(to: root.appending(path: "other.pdf"), draw: { _ in Data("another page".utf8) }, read: { RecoveryPage.code(in: $0) })
        XCTAssertEqual(j.problem?.title, "保存できませんでした")
        XCTAssertEqual(try files(), ["taken.pdf"], "nothing half made stays")
        XCTAssertEqual(rig.engine.count(.confirmRecovery), 0)
        XCTAssertTrue(m.lacksCode)

        let code = await save(j)
        XCTAssertEqual(j.page, .done)
        XCTAssertFalse(m.lacksCode)
        let file = root.appending(path: "code.pdf")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        await m.locked()
        try await m.unlock(.recoveryCode(code))
        XCTAssertTrue(m.openedByCode)
    }

    /// The vault refuses it after the file was saved: that file would only mislead, and the earlier code counts.
    func testACodeThatWasRefusedLeavesNoFileAndTheEarlierOne() async throws {
        let m = try await opened()
        m.begin(.recovery)
        var j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        let first = await save(j, "first.pdf")
        j.stop()
        m.begin(.recovery)
        j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        rig.engine.failing.withLock { $0[.confirmRecovery] = .notCommitted }
        await save(j, "second.pdf")
        rig.engine.failing.withLock { $0 = [:] }
        XCTAssertEqual(j.problem?.title, "登録できませんでした")
        XCTAssertEqual(try files(), ["first.pdf"])
        XCTAssertEqual(m.savedCode, root.appending(path: "first.pdf"))
        await m.locked()
        try await m.unlock(.recoveryCode(first))
    }

    /// Nobody knows whether it was stored, so nothing is thrown away.
    func testAnUnclearEndKeepsTheFile() async throws {
        let m = try await opened(), rig = rig!
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        rig.engine.lying.withLock { $0[.confirmRecovery] = .indeterminate }
        await save(j)
        rig.engine.lying.withLock { $0 = [:] }
        XCTAssertEqual(try files(), ["code.pdf"])
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("捨てないでください"))
        XCTAssertNil(m.job)
    }

    func testPaperIsASecondChoiceAndNothingIsTypedBack() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        await j.isOnPaper()
        XCTAssertEqual(rig.engine.count(.confirmRecovery), 0, "it was never shown")
        await j.print { _ in false }
        XCTAssertNil(j.kept)
        await j.show()
        let code = try XCTUnwrap(j.shown)
        XCTAssertEqual(RecoveryPage.groups(of: code).count, 12)
        m.windowClosed()
        XCTAssertNil(j.shown)
        await j.isOnPaper()
        XCTAssertEqual(rig.engine.count(.confirmRecovery), 0, "nobody was looking at it")
        await j.show()
        XCTAssertEqual(j.shown, code, "what was written so far stays right")
        await j.isOnPaper()
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(try files(), [])
        await m.locked()
        try await m.unlock(.recoveryCode(code))
    }

    func testReplacingTheKeysEndsLockedAndSaysWhatToKeep() async throws {
        let m = try await opened()
        m.begin(.rotation)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        j.password = password
        await eventually { j.strength != nil }
        XCTAssertTrue(j.isSameAsNow && !j.ready, "a stolen password would open the new vault too")
        await newPassword(j)
        XCTAssertEqual(j.page, .save)
        j.later()
        XCTAssertEqual(j.page, .save, "the old code goes, so there must be a new one")
        let code = await save(j)
        XCTAssertEqual(j.page, .last)
        XCTAssertEqual(rig.engine.count(.rotate), 0)
        j.back()
        await newPassword(j, other + "-2")
        XCTAssertEqual(j.page, .last, "the file is still good")
        await j.next()
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNil(m.job)
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("確かめてから、前のバックアップと前の復旧コードを捨ててください"))
        await assertThrows(.unlockFailed) { try await m.unlock(.password(password)) }
        try await m.unlock(.password(other + "-2"))
        await m.locked()
        try await m.unlock(.recoveryCode(code))
    }

    func testAReplacementThatEndsEarlyTakesItsFileAway() async throws {
        let m = try await opened()
        for lock in [false, true] {
            m.begin(.rotation)
            let j = try XCTUnwrap(m.job)
            j.entry.text = password
            await j.next()
            await newPassword(j)
            await save(j)
            XCTAssertTrue(j.leavesCode)
            XCTAssertEqual(try files(), ["code.pdf"])
            if lock { await m.locked() } else { j.stop() }
            await eventually { (try? files()) == [] }
        }
        XCTAssertEqual(m.notice, "ロックしたので、途中の作業をやめました。今までのパスワードと復旧コードが使えます。さっきの復旧コードは使えません。保存したファイルは、USBメモリなどに移したものも、残っていたら消してください。")
        try await m.unlock(.password(password))
        // One that the vault refuses.
        m.begin(.rotation)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        await newPassword(j)
        await save(j)
        rig.engine.failing.withLock { $0[.rotate] = .storage }
        await j.next()
        rig.engine.failing.withLock { $0 = [:] }
        XCTAssertEqual(try files(), [])
        await m.locked()
        try await m.unlock(.password(password))
    }

    func testThePageHoldsTheCodeAndNothingElseSecret() throws {
        let code = "VLT1-" + (0..<11).map { "ABC\($0 % 10)D" }.joined(separator: "-") + "-XYZ"
        let page = try XCTUnwrap(RecoveryPage.make(code))
        XCTAssertEqual(RecoveryPage.code(in: page), code)
        XCTAssertEqual(PDFDocument(data: page)?.pageCount, 1)
        XCTAssertNil(RecoveryPage.code(in: Data("no page".utf8)))
        XCTAssertNil(PDFDocument(data: page)?.documentAttributes?[PDFDocumentAttribute.authorAttribute], "nobody's name")
    }

    func testALockTakesAJobAwayAndTellsAboutThePaper() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        await j.print { _ in true }
        await m.locked()
        XCTAssertNil(m.job)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(m.notice, "ロックしたので、途中の作業をやめました。さっきの復旧コードは使えません。紙に残していたら、捨ててください。")
        try await m.unlock(.password(password))
    }

    /// The sheet of paper may come out although the lock was faster than the answer.
    func testACodeThatIsBeingPrintedIsCalledUselessAfterALock() async throws {
        let m = try await opened(), j = try await recovering(m)
        await j.print { _ in false }
        XCTAssertFalse(j.leavesCode, "nothing was printed")
        XCTAssertNil(m.unfinished)
        await j.print { _ in
            XCTAssertTrue(j.leavesCode)
            XCTAssertEqual(m.unfinished?.onPaper, true, "if the app ends now")
            await m.locked()
            return true
        }
        XCTAssertNil(m.job)
        XCTAssertEqual(m.notice, "ロックしたので、途中の作業をやめました。さっきの復旧コードは使えません。紙に残していたら、捨ててください。")
        XCTAssertNil(m.unfinished, "it was said")
    }

    /// Whoever only looked at it may have written it down.
    func testACodeThatWasShownIsCalledUselessAfterALock() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        XCTAssertFalse(j.leavesCode)
        await j.show()
        j.hide()
        XCTAssertTrue(j.leavesCode)
        await m.locked()
        XCTAssertEqual(m.notice, "ロックしたので、途中の作業をやめました。さっきの復旧コードは使えません。紙に残していたら、捨ててください。")
    }

    /// On the page where the code is saved.
    private func recovering(_ m: AppModel) async throws -> Job {
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        XCTAssertEqual(j.page, .save)
        return j
    }
    /// The same for a replacement.
    private func replacing(_ m: AppModel) async throws -> Job {
        m.begin(.rotation)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        await newPassword(j)
        XCTAssertEqual(j.page, .save)
        return j
    }

    /// Something may hold the job a little longer than the window shows it.
    func testALockAfterTheEndKeepsTheOnlyCode() async throws {
        let m = await fresh(), j = try XCTUnwrap(m.job)
        await newPassword(j)
        let code = await save(j)
        XCTAssertNil(m.job)
        XCTAssertFalse(j.leavesCode)
        await m.locked()
        await gone(m)
        XCTAssertEqual(try files(), ["code.pdf"])
        try await m.unlock(.recoveryCode(code))
    }
    /// Whatever throws a file away has done it by then.
    private func gone(_ m: AppModel) async {
        await eventually { m.unfinished == nil }
        for _ in 0..<20 { _ = try? await background { usleep(5000) } }
    }

    func testClosingTheWindowAsksForTheNewPasswordAgainAndKeepsTheCode() async throws {
        let m = try await opened()
        var j = try await replacing(m)
        let code = await save(j)
        XCTAssertEqual(j.page, .last)
        m.windowClosed()
        XCTAssertEqual([j.page == .password, j.password.isEmpty, j.ready], [true, true, false])
        await newPassword(j)
        XCTAssertEqual(j.page, .last, "nothing has to be saved twice")
        await j.next()
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(try files(), ["code.pdf"])
        try await m.unlock(.recoveryCode(code))
        await m.locked()
        try await m.unlock(.password(other))

        // On paper, before the owner has said so.
        m.begin(.rotation)
        j = try XCTUnwrap(m.job)
        j.entry.text = other
        await j.next()
        await newPassword(j, password)
        var paper = ""
        await j.print { paper = $0; return true }
        m.windowClosed()
        XCTAssertEqual(j.page, .password)
        await newPassword(j, password)
        XCTAssertEqual([j.page == .save, j.kept == .printed], [true, true])
        await j.isOnPaper()
        await j.next()
        try await m.unlock(.recoveryCode(paper))
    }

    func testARefusedCodeOnPaperIsCalledUseless() async throws {
        let m = try await opened(), useless = "さっきの復旧コードは使えません。紙に残していたら、捨ててください。"
        var j = try await recovering(m)
        await j.print { _ in true }
        rig.engine.failing.withLock { $0[.confirmRecovery] = .notCommitted }
        await j.isOnPaper()
        rig.engine.failing.withLock { $0 = [:] }
        XCTAssertEqual(j.problem?.detail, "保存できませんでした。何も変えていません。" + useless)
        var second = ""
        await j.print { second = $0; return true }
        await j.isOnPaper()
        XCTAssertEqual(j.page, .done)
        j.stop()

        j = try await replacing(m)
        await j.show()
        await j.isOnPaper()
        rig.engine.failing.withLock { $0[.rotate] = .notCommitted }
        await j.next()
        rig.engine.failing.withLock { $0 = [:] }
        XCTAssertEqual(j.page, .password)
        XCTAssertEqual(j.problem?.detail, "保存できませんでした。何も変えていません。" + useless)
        await m.locked()
        try await m.unlock(.recoveryCode(second))
    }

    /// Touch ID may open it for days, and then nothing would.
    func testAWrongPasswordWithoutACodeIsAWarning() async throws {
        let m = try await opened(), warning = "いずれ開けなくなります"
        m.begin(.recovery)
        var j = try XCTUnwrap(m.job)
        j.entry.text = "not-this-one"
        await j.next()
        XCTAssertTrue(try XCTUnwrap(j.problem).detail.contains(warning))
        XCTAssertTrue(try XCTUnwrap(j.problem).detail.contains(String.eyeHint))
        j.stop()
        j = try await recovering(m)
        await save(j)
        j.stop()
        m.begin(.recovery)
        j = try XCTUnwrap(m.job)
        j.entry.text = "not-this-one"
        await j.next()
        XCTAssertFalse(try XCTUnwrap(j.problem).detail.contains(warning))
    }

    // MARK: The file of a code

    func testAnUnclearReplacementKeepsTheFile() async throws {
        let m = try await opened(), j = try await replacing(m)
        let code = await save(j)
        rig.engine.lying.withLock { $0[.rotate] = .indeterminate }
        await j.next()
        rig.engine.lying.withLock { $0 = [:] }
        XCTAssertTrue(try XCTUnwrap(m.notice).contains("捨てないでください"))
        await gone(m)
        XCTAssertEqual(try files(), ["code.pdf"])
        await m.start()
        try await m.unlock(.recoveryCode(code))
    }

    func testALockWhileTheFileIsWrittenLeavesNothing() async throws {
        // Nothing is given to the vault yet in a replacement, so nothing else would take that file away.
        for (written, replaces) in [(false, false), (true, false), (true, true)] {
            let m = try await opened()
            let j = replaces ? try await replacing(m) : try await recovering(m)
            let (here, go) = (expectation(description: "\(written)"), DispatchSemaphore(value: 0))
            let place = root.appending(path: "code.pdf")
            let saving = Task {
                await j.save(
                    to: place, draw: { if !written { here.fulfill(); go.wait() }; return RecoveryPage.make($0) },
                    read: { if written { here.fulfill(); go.wait() }; return RecoveryPage.code(in: $0) })
            }
            await fulfillment(of: [here], timeout: 30)
            XCTAssertEqual(try files(), written ? ["code.pdf"] : [])
            m.lock()
            go.signal()
            await saving.value
            XCTAssertEqual(try files(), [], "\(written) \(replaces)")
            XCTAssertEqual(rig.engine.count(.confirmRecovery), 0)
            XCTAssertNil(m.unfinished)
            XCTAssertNil(m.savedCode)
            try FileManager.default.removeItem(at: root)
        }
    }

    func testAFolderThatGoesToICloudIsRefused() async throws {
        let m = try await opened(), j = try await recovering(m)
        var asked: URL?
        await j.save(to: root.appending(path: "code.pdf"), draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) }) { asked = $0; return true }
        XCTAssertEqual(asked?.standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(j.problem?.title, "iCloudに送られる場所です")
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(rig.engine.count(.confirmRecovery), 0)
    }

    /// The vault would refuse it too, but by then the file would have its name.
    func testAFileWithAnotherCodeNeverCounts() async throws {
        let m = try await opened(), j = try await recovering(m)
        let another = "VLT1-" + (0..<11).map { "ABC\($0 % 10)D" }.joined(separator: "-") + "-XYZ"
        await j.save(to: root.appending(path: "code.pdf"), draw: { _ in RecoveryPage.make(another) }, read: { RecoveryPage.code(in: $0) })
        XCTAssertEqual(j.problem?.title, "保存できませんでした")
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(rig.engine.count(.confirmRecovery), 0)
    }

    func testAFileThatTheOwnerReplacedIsNotThrownAway() async throws {
        let m = try await opened(), j = try await replacing(m)
        await save(j)
        try Data("mine".utf8).write(to: root.appending(path: "code.pdf"))
        j.stop()
        await gone(m)
        XCTAssertEqual(try files(), ["code.pdf"])
    }

    func testARefusedCodeIsNotOfferedAgain() async throws {
        let m = try await opened(), j = try await recovering(m)
        rig.engine.failing.withLock { $0[.confirmRecovery] = .notCommitted }
        var codes: [String] = []
        await j.print { codes.append($0); return true }
        await j.isOnPaper()
        rig.engine.failing.withLock { $0 = [:] }
        await j.print { codes.append($0); return true }
        XCTAssertEqual(Set(codes).count, 2)
        await j.isOnPaper()
        await m.locked()
        try await m.unlock(.recoveryCode(codes[1]))
    }

    // MARK: The app ends

    /// What macOS keeps for the app, thrown away after the test.
    private func settings() -> UserDefaults {
        let name = "gluon-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }
    private func again(_ store: UserDefaults) async -> AppModel {
        let m = AppModel(rig.transport(), store: store)
        m.readingTime = .zero
        await m.start()
        return m
    }

    func testAnAppThatEndedInTheMiddleTellsAboutItsCode() async throws {
        _ = try await opened()
        let store = settings(), useless = "前回は、新しい復旧コードを登録する前に終わりました。そのときの復旧コードは使えません。"
        // In a function of its own, so that nothing of that window is left.
        func ends(_ act: (Job) async -> Void) async throws {
            let m = await again(store)
            await act(try await replacing(m))
        }
        try await ends { await self.save($0) }
        XCTAssertEqual(try files(), ["code.pdf"])
        XCTAssertFalse(String(describing: store.dictionaryRepresentation()).contains("VLT1"))
        var m = await again(store)
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(m.notice, useless + "保存したファイルは、USBメモリなどに移したものも、残っていたら消してください。")
        m = await again(store)
        XCTAssertNil(m.notice, "once is enough")

        try await ends { await $0.show() }
        m = await again(store)
        XCTAssertEqual(m.notice, useless + "紙に残していたら、捨ててください。")
        // The owner did all that is needed before the end.
        try await ends { await $0.show(); $0.stop() }
        m = await again(store)
        XCTAssertNil(m.notice)
    }

    /// The agent goes on without the window, and knows how it ended.
    func testAnAppThatEndedDuringTheLastStepLearnsWhatBecameOfItsFile() async throws {
        for refused in [false, true] {
            _ = try await opened()
            let (store, later) = (settings(), settings()), m = await again(store), j = try await replacing(m)
            let code = await save(j)
            if refused { rig.engine.failing.withLock { $0[.rotate] = .notCommitted } }
            let hold = Hold(rig, .rotate), ending = Task { await j.next() }
            await fulfillment(of: [hold.reached], timeout: 30)
            // What macOS has at this moment is all that the next start gets.
            later.set(store.data(forKey: "unfinishedRecoveryCode"), forKey: "unfinishedRecoveryCode")
            rig.dropConnections()
            let starting = Task { await again(later) }
            hold.release()
            let n = await starting.value
            await ending.value
            rig.engine.failing.withLock { $0 = [:] }
            XCTAssertNil(n.unfinished)
            XCTAssertEqual(try files(), refused ? [] : ["code.pdf"])
            XCTAssertEqual(n.savedCode, refused ? nil : root.appending(path: "code.pdf"))
            XCTAssertTrue(try XCTUnwrap(n.notice).contains(refused ? "鍵は入れ替わっていません" : "鍵を入れ替えました"))
            if !refused { try await n.unlock(.recoveryCode(code)) }
            try FileManager.default.removeItem(at: root)
        }
    }

    /// Only what was there when the app started is from the last time.
    func testALostConnectionIsNotTakenForAnEndedApp() async throws {
        _ = try await opened()
        let store = settings(), m = await again(store)
        func begin() async throws { await save(try await replacing(m)) } // nothing here keeps the job
        try await begin()
        // As in the moment before its file is gone.
        let mark = m.unfinished
        rig.dropConnections()
        await eventually { m.losses == 1 }
        await gone(m)
        XCTAssertEqual(try files(), [])
        let notice = try XCTUnwrap(m.notice)
        XCTAssertTrue(notice.contains("常駐との接続が切れた"))
        XCTAssertNotNil(mark)
        m.unfinished = mark
        await m.start()
        XCTAssertEqual(m.phase, .open, "it was reached again")
        XCTAssertEqual(m.notice, notice)
    }

    func testQuittingAsksAboutACodeThatDoesNotCount() async throws {
        let m = try await opened()
        XCTAssertNil(m.lostByQuitting)
        let j = try await replacing(m)
        XCTAssertNil(m.lostByQuitting, "nothing is outside yet")
        await save(j)
        XCTAssertEqual(m.lostByQuitting, "さっきの復旧コードは使えません。保存したファイルは、USBメモリなどに移したものも、残っていたら消してください。今までのパスワードと復旧コードは、そのまま使えます。")
        m.quit()
        XCTAssertEqual(try files(), [], "at once: nothing is left to do it later")
        XCTAssertNil(m.unfinished)
    }

    func testTheReminderToMoveTheFileStaysUntilItIsGone() async throws {
        _ = try await opened()
        let store = settings(), m = await again(store), j = try await recovering(m), file = root.appending(path: "code.pdf")
        await save(j)
        var n = await again(store)
        XCTAssertEqual(n.savedCode, file)
        try FileManager.default.removeItem(at: file)
        n = await again(store)
        await eventually { n.savedCode == nil }
        n = await again(store)
        XCTAssertNil(n.savedCode)
    }

    func testAnotherJobDoesNotPushAwayOneThatHasBegun() async throws {
        let m = try await opened()
        m.begin(.recovery)
        let j = try XCTUnwrap(m.job)
        j.entry.text = password
        await j.next()
        m.begin(.importing)
        XCTAssertTrue(m.job === j)
        j.stop()
        XCTAssertNil(m.job)
        XCTAssertEqual(m.phase, .open)
    }

    func testABackupIsMadeCheckedAndRestoredInPlaceOfALockedVault() async throws {
        let m = try await opened(), place = root.appending(path: "a.gluonbackup")
        try await m.add(.login, login("one"), request: UUID())
        let b = Job(.backup, m)
        b.entry.text = password
        await b.backUp(to: place)
        XCTAssertEqual(b.report?.items, 1)
        b.entry.text = password
        let v = Job(.verify, m)
        v.choose(place)
        v.entry.text = password
        await v.next()
        XCTAssertEqual(v.report?.items, 1)
        let again = Job(.backup, m)
        again.entry.text = password
        await again.backUp(to: place)
        XCTAssertEqual(again.problem?.title, "同じ名前のファイルがあります")

        m.lockToRestore()
        let j = try XCTUnwrap(m.job)
        XCTAssertTrue(j.hadVault)
        j.choose(place)
        j.entry.text = password
        await j.next()
        XCTAssertEqual(j.page, .found)
        await j.next()
        rig.touch.owner = .no
        await newPassword(j)
        XCTAssertEqual(j.asking.outcome, .refused("取り消しました。何も変えていません"))
        XCTAssertEqual(j.page, .password)
        rig.touch.owner = .yes
        await j.next()
        XCTAssertEqual(j.page, .save)
        j.later()
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(m.items.map(\.title), ["one"])
        await m.locked()
        try await m.unlock(.password(other))
    }

    func testStartingOverNeedsTheOwner() async throws {
        let m = try await opened()
        await m.locked()
        m.begin(.startOver)
        let j = try XCTUnwrap(m.job), asked = rig.touch.texts.count
        rig.touch.owner = .no
        await newPassword(j)
        XCTAssertEqual([j.page == .password, m.phase == .locked], [true, true])
        rig.touch.owner = .yes
        await j.next()
        XCTAssertEqual(rig.touch.texts.count, asked + 2)
        XCTAssertEqual([j.page == .save, m.phase == .open], [true, true])
        j.later()
        XCTAssertNil(m.job)
    }

    func testAStoppedVaultIsReadBeforeAnythingChanges() async throws {
        let m = try await opened()
        try await m.add(.login, login("one"), request: UUID())
        await m.locked()
        try loseTheNote()
        await assertThrows(.anchorMissing) { try await m.unlock(.password(password)) }
        let found = try await m.rescuable()
        let j = Job(.rescue, m)
        j.entry.text = "wrong"
        await j.examine(found[0])
        XCTAssertNil(m.job)
        XCTAssertNotNil(j.problem)
        j.entry.text = password
        await j.examine(found[0])
        XCTAssertTrue(m.job === j, "\(String(describing: j.problem)) \(m.phase)")
        XCTAssertEqual(j.found?.items, 1)
        await j.next()
        await newPassword(j)
        let code = await save(j)
        XCTAssertEqual(j.page, .done)
        XCTAssertEqual(m.items.map(\.title), ["one"])
        await m.locked()
        try await m.unlock(.recoveryCode(code))
    }

    /// The window is closed over a password that is being made up.
    func testNothingIsShownWhenTheWindowComesBack() async throws {
        let m = await fresh(), j = try XCTUnwrap(m.job)
        j.password = other
        m.windowClosed()
        XCTAssertEqual(j.password, "")
        let setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        await m.follow(setup)
        XCTAssertTrue(m.job === j)
        XCTAssertNil(m.notice)
    }

    private final class Mac: Registration {
        var status = Registered.no
        let after: Registered
        var opened = 0
        init(after: Registered) { self.after = after }
        func register() throws { status = after }
        func unregister() async throws {}
        func openSettings() { opened += 1 }
    }

    /// macOS nearly always lets the background part run, and then there is no page about it.
    func testTheFirstStartGoesStraightToThePassword() async throws {
        let mac = Mac(after: .yes), m = AppModel(newRig().transport())
        let setup = AgentSetup(mac, signed: true, placed: true, greet: {})
        await setup.look()
        XCTAssertEqual(setup.step, .explain)
        await m.follow(setup)
        XCTAssertEqual(setup.step, .ready)
        XCTAssertNil(m.job)
        await m.follow(setup)
        XCTAssertEqual(m.job?.page, .password)
        XCTAssertEqual(mac.opened, 0)
    }

    func testTheFirstRunWaitsForThePermissionAndGoesOnByItself() async throws {
        let mac = Mac(after: .waiting), m = AppModel(newRig().transport())
        let setup = AgentSetup(mac, signed: true, placed: true, greet: {})
        await setup.look()
        await m.follow(setup)
        XCTAssertEqual(setup.step, .approval)
        XCTAssertEqual(mac.opened, 0, "the settings open only from a button")
        await m.follow(setup)
        XCTAssertEqual(m.job?.page, .allow)
        await setup.allow()
        XCTAssertEqual(mac.opened, 1)
        mac.status = .yes
        await setup.waitForApproval(every: .milliseconds(1))
        await m.follow(setup)
        XCTAssertEqual(m.job?.page, .password)
    }
    /// Somebody switched it off. Only the owner may switch it on again.
    func testAPartThatWorkedBeforeIsNotRegisteredAgain() async throws {
        let mac = Mac(after: .yes), m = AppModel(newRig().transport())
        let setup = AgentSetup(mac, signed: true, placed: true, worked: true, greet: {})
        await setup.look()
        await m.follow(setup)
        XCTAssertEqual([setup.step == .explain, m.job == nil], [true, true])
    }

    func testAFirstStartCanAlsoBeARestore() async throws {
        let m = await fresh()
        m.begin(.restore)
        let j = try XCTUnwrap(m.job)
        XCTAssertEqual([j.kind == .restore, j.hadVault], [true, false])
        j.stop()
        XCTAssertEqual(m.job?.kind, .firstRun)
    }

    /// macOS starts it again, so nothing is said if that is quick.
    func testAnAgentThatComesBackIsFoundAgain() async throws {
        let m = try await opened(), setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        rig.dropConnections()
        await eventually { m.losses == 1 }
        XCTAssertEqual(m.items, [])
        XCTAssertEqual(m.trouble, .unreachable)
        await m.reconnect(setup)
        XCTAssertNil(m.trouble)
        XCTAssertNotEqual(m.phase, .starting)
    }
}

@MainActor final class RulesTests: RigCase {
    func testOnlyLooserRulesAskTheOwner() async throws {
        let m = try await opened()
        await m.refreshRules()
        var r = try XCTUnwrap(m.rules)
        XCTAssertEqual(r, Rules())
        let asked = rig.touch.texts.count
        (r.idleMinutes, r.touch, r.menuBar) = (2, false, false)
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.count, asked)
        XCTAssertEqual(rig.agent.rules, r)
        XCTAssertEqual(rig.kept.all, [r])

        rig.touch.owner = .no
        for change in [{ $0.idleMinutes = 3 }, { $0.touch = true }] as [(inout Rules) -> Void] {
            var looser = r
            change(&looser)
            await assertThrows(.notConfirmed) { try await m.setRules(looser) }
            XCTAssertEqual(rig.agent.rules, r)
        }
        rig.touch.owner = .yes
        r.idleMinutes = 5
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、使わないときのロックを2分から5分に変更")
        XCTAssertEqual(m.rules, r)
    }

    func testTheWindowAsksEachTimeUntilTheOwnerSaysOtherwise() async throws {
        let m = try await opened()
        try await m.add(.login, login("a"), request: UUID())
        try await m.setRules(Rules()) // nothing looser, so nothing is asked
        var r = Rules()
        r.asks = false
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.setRules(r) }
        await assertThrows(.notConfirmed) { try await m.reveal(.secret) }
        rig.touch.owner = .yes
        rig.clock.advance(Gate.cancelWindow)
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、開いている保管庫の中身を、毎回の確認なしで表示、コピーすることを許可")
        XCTAssertNil(rig.kept.all.last?.stored["asks"], "or any program could say so")

        let asked = rig.touch.texts.count
        try await m.reveal(.secret)
        XCTAssertEqual(m.revealed[.secret], "dummy-secret")
        try await m.copy(.secret)
        XCTAssertEqual(rig.clipboard.text, "dummy-secret")
        XCTAssertEqual(rig.touch.texts.count, asked)
        var p = Patch()
        p.username = "you"
        try await m.edit(try XCTUnwrap(m.selected), p)
        XCTAssertEqual(rig.touch.texts.count, asked + 1, "a change still asks")
        r.asks = true
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.count, asked + 1, "taking it back asks nothing")
    }

    func testNoRuleLocksLaterThanTheLimit() async throws {
        let m = try await opened()
        for minutes in [0, 11, 1000] {
            var r = Rules()
            r.idleMinutes = minutes
            await assertThrows(.badRequest) { try await m.setRules(r) }
        }
        XCTAssertEqual(Rules(stored: ["idleMinutes": 500, "touch": "no", "menuBar": false]).idleMinutes, 10)
        XCTAssertFalse(Rules(stored: ["menuBar": false]).menuBar)
        XCTAssertEqual(Rules(stored: Rules().stored), Rules())
        XCTAssertEqual(Rules(stored: ["quick": 2]).quick, .like1Password)
        XCTAssertEqual(Rules(stored: ["quick": 9]).quick, .own)
    }

    func testAShorterTimeCounts() async throws {
        let m = try await opened()
        var r = Rules()
        r.idleMinutes = 1
        try await m.setRules(r)
        rig.clock.advance(.seconds(59))
        rig.around.idle = .seconds(59)
        rig.agent.check()
        XCTAssertTrue(rig.agent.isOpen)
        rig.clock.advance(.seconds(2))
        rig.around.idle = .seconds(61)
        rig.agent.check()
        XCTAssertFalse(rig.agent.isOpen)
    }

    func testALateYesDoesNotLoosenARule() async throws {
        let m = try await opened(), window = VaultClient(rig.transport())
        var strict = Rules(), loose = Rules()
        (strict.idleMinutes, loose.idleMinutes) = (1, 5)
        try await m.setRules(strict)
        let agent = rig.agent
        rig.touch.answersLate = true
        rig.touch.meanwhile = { agent.lock() }
        await assertThrows(.notConfirmed, "locked") { try await m.setRules(loose) }
        XCTAssertEqual(agent.rules, strict)
        // The gate drops these answers too, so the agent's own look is reached only from here on.
        let caller = Caller()
        agent.joined(caller)
        func ask() async -> Int32 {
            var bytes = [UInt8]()
            Value.list([.number(5), .flag(true), .flag(true), .number(1), .flag(true)]).write(to: &bytes)
            return await agent.answer(AgentOp.setRules.rawValue, Data(bytes), nil, from: caller).0
        }
        rig.touch.meanwhile = { try await background { try window.setRules(Rules(minutes: 1, touch: false, menuBar: true, quick: 1)) } }
        let code = await ask()
        XCTAssertEqual(code, Failure.notConfirmed.rawValue, "it was a yes to a change of something else")
        XCTAssertFalse(agent.rules.touch)
        XCTAssertEqual(agent.rules.idleMinutes, 1)
        rig.touch.meanwhile = nil
        let again = await ask()
        XCTAssertEqual([again, Int32(agent.rules.idleMinutes)], [0, 5])
    }

    /// While a new code is being kept, only the agent's own limit counts, and only as long as that window
    /// and that unlocking last.
    func testPaperGivesTimeOnlyWhileItIsThere() async throws {
        let m = try await opened(), agent = rig.agent
        var r = Rules()
        r.idleMinutes = 1
        try await m.setRules(r)
        let page = Caller()
        func paper(_ on: Bool = true) async {
            var bytes = [UInt8]()
            Value.list([.flag(on)]).write(to: &bytes)
            let code = await agent.answer(AgentOp.paper.rawValue, Data(bytes), nil, from: page).0
            XCTAssertEqual(code, 0)
        }
        func isOpen(after idle: Duration) -> Bool {
            rig.around.idle = idle
            agent.check()
            rig.around.idle = .zero
            return agent.isOpen
        }
        agent.joined(page)
        await paper()
        XCTAssertTrue(isOpen(after: .seconds(120)), "somebody is busy with it")
        XCTAssertFalse(isOpen(after: .seconds(600)), "but not for ever")

        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        XCTAssertFalse(isOpen(after: .seconds(120)), "the code was worth nothing after the lock")

        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        await paper()
        agent.left(page.id)
        XCTAssertFalse(isOpen(after: .seconds(120)), "the window has gone")
    }

    func testWithoutTouchIDOnlyThePasswordOpens() async throws {
        let m = try await opened()
        await m.locked()
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        XCTAssertFalse(m.touchLater)
        var r = Rules()
        r.touch = false
        try await m.setRules(r)
        await m.refreshTouchID()
        XCTAssertFalse(m.touchID)
        XCTAssertFalse(m.touchLater, "it is not wanted")
        try await m.unlock(.password(password))
        await m.locked()
        await m.refreshTouchID()
        XCTAssertFalse(m.touchID)
        r.touch = true
        try await m.setRules(r)
        await m.refreshTouchID()
        XCTAssertTrue(m.touchLater)
    }
}

@MainActor final class MenuBarTests: RigCase {
    private final class FakeWindow: WindowApp {
        var running = true
        var calls: [String] = []
        func open(settings: Bool) { calls.append(settings ? "settings" : "open") }
        func openQuick() { calls.append("quick") }
        func quit() { calls.append("quit"); running = false }
    }
    private func titles(_ bar: MenuBar) -> [String] {
        bar.menuNeedsUpdate(bar.menu)
        return bar.menu.items.filter { !$0.isSeparatorItem }.map(\.title)
    }
    private func press(_ title: String, _ bar: MenuBar) {
        _ = NSApplication.shared // or a menu does nothing, when no test before this one made it
        bar.menuNeedsUpdate(bar.menu)
        bar.menu.performActionForItem(at: bar.menu.indexOfItem(withTitle: title))
    }

    func testItTellsTheStateAndNothingStored() async throws {
        let m = try await opened(), window = FakeWindow(), bar = MenuBar(rig.agent, window)
        try await m.add(.login, login("Example Mail"), request: UUID())
        XCTAssertEqual(titles(bar), ["試用版（替えのきく秘密だけ）", "開いています", "Gluonを開く", "検索…（⇧⌥Space）", "今すぐロック", "設定…", "Gluonを終了（ロックしません）", "ロックして終了"])
        press("今すぐロック", bar)
        XCTAssertFalse(rig.agent.isOpen)
        await eventually { m.phase == .locked }
        XCTAssertEqual(titles(bar), ["試用版（替えのきく秘密だけ）", "ロック中", "Gluonを開く", "検索…（⇧⌥Space）", "設定…", "Gluonを終了"])
        window.running = false
        XCTAssertEqual(titles(bar), ["試用版（替えのきく秘密だけ）", "ロック中", "Gluonを開く", "検索…（⇧⌥Space）", "設定…"])
    }

    func testItTellsInTimeThatTheSignatureRunsOut() async throws {
        let m = try await opened(), window = FakeWindow()
        func told(_ days: Double) -> [String] { titles(MenuBar(rig.agent, window, runout: Runout(.now + days * 86400))).filter { $0.contains("期限") } }
        XCTAssertEqual(told(31), [])
        XCTAssertEqual(told(29), ["Gluonの署名の期限が近づいています…"])
        XCTAssertEqual(told(-1), ["Gluonの署名の期限が切れました…"])
        press("Gluonの署名の期限が切れました…", MenuBar(rig.agent, window, runout: Runout(.now)))
        await eventually { m.wantsSettings }
    }

    func testItActsOnTheWindow() async throws {
        let m = try await opened(), window = FakeWindow(), bar = MenuBar(rig.agent, window)
        press("Gluonを開く", bar)
        press("設定…", bar)
        await eventually { m.wantsSettings }
        press("ロックして終了", bar)
        XCTAssertFalse(rig.agent.isOpen)
        press("設定…", bar)
        XCTAssertEqual(window.calls, ["open", "open", "quit", "settings"], "one that is not running is started for its settings")
    }

    private final class FakeKeys: KeyWatch {
        var key = QuickKey.off
        var pressed: @MainActor () -> Void = {}
        func watch(_ key: QuickKey, _ pressed: @escaping @MainActor () -> Void) { (self.key, self.pressed) = (key, pressed) }
    }
    func testTheKeysOpenTheSearchAndFollowTheSetting() async throws {
        let m = try await opened(), window = FakeWindow(), keys = FakeKeys(), bar = MenuBar(rig.agent, window, keys: keys)
        var shown = 0
        m.showQuick = { shown += 1 }
        bar.follow()
        XCTAssertEqual(keys.key, .own)
        keys.pressed()
        await eventually { shown == 1 }
        rig.agent.openSearch()
        await eventually { shown == 2 }
        window.running = false
        keys.pressed()
        XCTAssertEqual(window.calls, ["quick"], "one that is not running is started for it")
        let asked = rig.touch.texts.count
        var r = Rules()
        (r.quick, r.menuBar) = (.like1Password, false)
        try await m.setRules(r)
        XCTAssertEqual(rig.touch.texts.count, asked, "it makes nothing easier to open")
        XCTAssertEqual(keys.key, .like1Password, "also without the menu bar")
        r.quick = .off
        try await m.setRules(r)
        XCTAssertEqual(keys.key, .off)
    }

    func testItHearsEveryChange() async throws {
        var heard = 0
        let m = try await opened()
        rig.agent.changed = { heard += 1 }
        await m.locked()
        XCTAssertEqual(heard, 1)
        try await m.unlock(.password(password))
        XCTAssertEqual(heard, 2)
    }
}

@MainActor final class ChromePageTests: XCTestCase {
    func testItWritesOneFileOnlyWhenAskedAndTakesItBack() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "Gluon.app"), chrome = root.appending(path: "Chrome")
        let setup = ChromeSetup(app: app, chrome: chrome), page = ChromePage(setup)
        page.install()
        XCTAssertNotNil(page.problem)
        XCTAssertFalse(files.fileExists(atPath: chrome.path), "Chrome was never there")
        try files.createDirectory(at: chrome, withIntermediateDirectories: true)
        try files.createDirectory(at: app.appending(path: "Contents/Helpers"), withIntermediateDirectories: true)
        try Data().write(to: app.appending(path: "Contents/Helpers/gluon-chrome-host"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appending(path: "Contents/Helpers/gluon-chrome-host").path)
        page.look()
        XCTAssertEqual(page.state, .none)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: chrome.path), [])
        page.install()
        XCTAssertNil(page.problem)
        XCTAssertEqual(page.state, .ours)
        XCTAssertEqual(try String(contentsOf: setup.file, encoding: .utf8), page.contents, "what was shown is what is written")
        let beside = setup.file.deletingLastPathComponent().appending(path: "another.json")
        try Data().write(to: beside)
        try Data("{}".utf8).write(to: setup.file)
        page.look()
        XCTAssertEqual(page.state, .other)
        page.remove()
        XCTAssertEqual(page.state, .none)
        XCTAssertTrue(files.fileExists(atPath: beside.path))
    }
}
