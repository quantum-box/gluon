import XCTest
@testable import GluonAgentCore
@testable import GluonCore
@testable import GluonPhoneLink

/// Two Macs, each with its own agent, vault and owner.
@MainActor final class SyncTests: RigCase {
    private let server = FakeServer()
    private let post = FakePost()
    /// The real ones, for the one test that wants them.
    private var real: (server: SyncServer, post: RelayMailbox)?
    private var rigs: [Rig] = []

    override func tearDown() async throws {
        for r in rigs { r.engine.end() }
        rigs = []
        try await super.tearDown()
    }

    private func mac(_ name: String) async throws -> (Rig, AppModel) {
        let r = Rig(root.appending(path: name), syncer: real.map { Syncer($0.server, $0.post, every: .milliseconds(500)) } ?? Syncer(server, post, every: .milliseconds(5)))
        rigs.append(r)
        let m = AppModel(r.transport())
        m.readingTime = .zero
        await m.start()
        try await m.create(password: password)
        return (r, m)
    }
    /// Some time passes, and the agent looks after everything.
    private func tick(_ r: Rig) {
        r.clock.advance(Syncer.every)
        r.agent.check()
    }
    private func eventually(_ note: String = "", ticking: [Rig], line: UInt = #line, _ yes: () async -> Bool) async {
        for _ in 0..<600 {
            if await yes() { return }
            ticking.forEach(tick)
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("never happened \(note)", line: line)
    }
    private func both() async throws -> (one: (Rig, AppModel), two: (Rig, AppModel)) {
        let (one, two) = (try await mac("one"), try await mac("two"))
        try await one.1.startSync()
        let code = try await one.1.invite()
        let met = Task { try await one.1.meet() }
        let there = try await two.1.join(code: code), here = try await met.value
        XCTAssertEqual(here, there)
        XCTAssertEqual(here.count, 6)
        try await two.1.confirmJoin()
        XCTAssertTrue(two.0.touch.texts.last!.contains("\(here.prefix(3)) \(here.dropFirst(3))"))
        try await one.1.admit()
        XCTAssertTrue(one.0.touch.texts.last!.contains("\(here.prefix(3)) \(here.dropFirst(3))"))
        await eventually("joined", ticking: [one.0, two.0]) {
            await two.1.refreshSync()
            return two.1.sync?.situation == .on && two.1.sync?.last != nil
        }
        return (one, two)
    }

    func testAnItemGoesFromOneMacToTheOther() async throws {
        let (one, two) = try await both()
        try await one.1.add(.login, login("Example", secret: "dummy-to-share"), request: UUID())
        await eventually(ticking: [one.0, two.0]) { two.1.items.map(\.title) == ["Example"] }
        two.1.selection = two.1.items.first?.id
        try await two.1.reveal(.secret)
        XCTAssertEqual(two.1.revealed[.secret], "dummy-to-share")
        let sent = await server.all
        XCTAssertNil(sent.range(of: Data("Example".utf8)))
        XCTAssertNil(sent.range(of: Data("dummy-to-share".utf8)))
        await one.1.refreshSync()
        XCTAssertEqual(one.1.sync?.devices.count, 2)
        XCTAssertEqual(one.1.sync?.devices.filter(\.isThis).count, 1)
        XCTAssertNil(one.1.sync?.trouble)
    }

    func testNothingIsSentOrSharedWithoutAYes() async throws {
        let (r, m) = try await mac("one")
        r.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.startSync() }
        tick(r)
        try await Task.sleep(for: .milliseconds(100))
        let asked = await server.asked
        XCTAssertEqual(asked, 0)
        r.touch.owner = .yes
        try await m.startSync()
        let (other, n) = try await mac("two")
        let code = try await m.invite()
        let met = Task { try await m.meet() }
        _ = try await n.join(code: code)
        _ = try await met.value
        r.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.admit() }
        await m.refreshSync()
        XCTAssertEqual(m.sync?.devices.count, 1)
        other.touch.owner = .no
        await assertThrows(.notConfirmed) { try await n.confirmJoin() }
        await n.refreshSync()
        XCTAssertEqual(n.sync?.situation, .off)
    }

    /// The agent looks for the first time only after the owner has begun, and there is no item that would tell the window.
    func testAMeetingRightAfterUnlockingGoesOnAndTheWindowHears() async throws {
        let (one, two) = (try await mac("one"), try await mac("two"))
        try await one.1.startSync()
        let code = try await one.1.invite()
        let met = Task { try await one.1.meet() }
        let there = Task { try await two.1.join(code: code) }
        tick(two.0)
        let digits = (try await met.value, try await there.value)
        XCTAssertEqual(digits.0, digits.1)
        tick(two.0)
        try await two.1.confirmJoin()
        try await one.1.admit()
        await eventually(ticking: [one.0, two.0]) { two.1.sync?.situation == .on && one.1.sync?.devices.count == 2 }
    }

    func testOnlyTheWindowCanDoAnyOfThis() async throws {
        let (r, m) = try await mac("one")
        try await m.startSync()
        let t = r.transport()
        for op: Op in [.syncState, .syncRequest, .syncAnswered, .syncStep, .syncInvite, .syncApplicant, .syncAdmit, .syncJoin, .syncJoined, .syncConfirm, .shareState, .shareGreet, .shareGreeted, .shareAnswer, .shareAnswered, .shareKeep, .passwordHint, .passwordFits, .spareState, .spareNew, .spareMake, .spareShow, .spareEnter, .spareRequest, .spareAnswered] {
            await assertThrows(.notAllowed, "\(op)") { _ = try await background { try t.send(op.rawValue, [0x81, 1], nil) } }
        }
        let hint = try await m.passwordHint()
        XCTAssertEqual(hint?.count, 19, "for the phone, in the picture")
        await assertThrows(.notFound, "no digits have been compared") { try await m.admit() }
        await assertThrows(.badSyncCode) { _ = try await m.join(code: "https://example.test") }
        let (_, n) = try await mac("two")
        await assertThrows(.badSyncCode) { _ = try await n.join(code: SyncCode.text(Data([0, 9, 9]))) }
        await assertThrows(.unsupportedFormat, "from a later version") { _ = try await n.join(code: SyncCode.text(Data([9, 9, 9]))) }
    }

    func testALockEndsEverything() async throws {
        let (r, m) = try await mac("one")
        try await m.startSync()
        _ = try await m.invite()
        let met = Task { try await m.meet() }
        try await Task.sleep(for: .milliseconds(50))
        r.agent.lock()
        do { _ = try await met.value; XCTFail("it went on") } catch {}
        await eventually { m.phase == .locked }
        XCTAssertNil(m.sync)
        let before = await server.asked
        tick(r)
        try await Task.sleep(for: .milliseconds(100))
        let after = await server.asked
        XCTAssertEqual(before, after)
        for _ in 0..<200 {
            if await post.letters.isEmpty { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("a letter stays behind")
    }

    func testWithoutTheServerTheVaultGoesOnAndCatchesUpLater() async throws {
        let (one, two) = try await both()
        await server.set(down: true)
        try await one.1.add(.login, login("Later"), request: UUID())
        await eventually(ticking: [one.0]) {
            await one.1.refreshSync()
            return one.1.sync?.trouble == .syncUnreachable
        }
        XCTAssertEqual(one.1.phase, .open)
        await server.set(down: false)
        await eventually(ticking: [one.0, two.0]) { two.1.items.map(\.title) == ["Later"] }
        await one.1.refreshSync()
        XCTAssertNil(one.1.sync?.trouble)
    }

    func testTheOwnerChoosesBetweenTwoVersions() async throws {
        let (one, two) = try await both()
        try await one.1.add(.login, login("Example", secret: "first"), request: UUID())
        await eventually(ticking: [one.0, two.0]) { two.1.items.count == 1 }
        await server.set(down: true) // so that neither knows of the other's change
        try await one.1.edit(try XCTUnwrap(one.1.items.first), login("Example", secret: "from one"))
        try await two.1.edit(try XCTUnwrap(two.1.items.first), login("Example", secret: "from two"))
        await server.set(down: false)
        let id = try XCTUnwrap(one.1.items.first?.id)
        await eventually(ticking: [one.0, two.0]) {
            await one.1.refreshSync()
            return one.1.sync?.conflicts == [id]
        }
        let choices = try await one.1.choices(id)
        XCTAssertEqual(choices.count, 2)
        let other = try XCTUnwrap(choices.first { !$0.differences.isEmpty })
        XCTAssertEqual(other.differences, .secret)
        try await one.1.choose(id, other, seen: choices)
        for m in [one.1, two.1] {
            await eventually(ticking: [one.0, two.0]) {
                m.selection = nil
                m.selection = id
                try? await m.reveal(.secret)
                await m.refreshSync()
                return m.revealed[.secret] == "from two" && m.sync?.conflicts == []
            }
        }
    }

    // MARK: The Secret Key

    /// A Mac that syncs, and whose Secret Key works. Returns the code as it is in the owner's file.
    private func withKey() async throws -> (Rig, AppModel, String) {
        let (r, m) = try await mac("one")
        try await m.startSync()
        try await m.add(.login, login("Example", secret: "dummy-to-keep"), request: UUID())
        let file = root.appending(path: "key.pdf")
        try await m.makeKey(password: password, at: file, draw: { KeyPage.make($0) }, read: { KeyPage.code(in: $0) }, isShared: { _ in false })
        await eventually("on the server", ticking: [r]) {
            await m.refreshSync()
            return m.sync?.key == .ready
        }
        return (r, m, try XCTUnwrap(KeyPage.code(in: try Data(contentsOf: file))))
    }

    func testANewMacStartsWithTheSecretKeyAlone() async throws {
        let (one, m, code) = try await withKey()
        let shown = try await m.showKey()
        XCTAssertEqual(shown, code)
        one.agent.lock() // as if it were lost
        let (two, n) = try await mac("two")
        await assertThrows(.badSecretKey, "another password") { try await n.enter(key: code, password: "not the password") }
        await assertThrows(.badSecretKey, "a slip") { try await n.enter(key: String(code.dropLast()) + (code.hasSuffix("0") ? "1" : "0"), password: password) }
        two.touch.owner = .no
        await assertThrows(.notConfirmed) { try await n.enter(key: code, password: password) }
        two.touch.owner = .yes
        try await n.enter(key: code, password: password)
        await eventually("the items", ticking: [two]) { n.items.map(\.title) == ["Example"] }
        n.selection = n.items.first?.id
        try await n.reveal(.secret)
        XCTAssertEqual(n.revealed[.secret], "dummy-to-keep")
        await n.refreshSync()
        XCTAssertEqual(n.sync?.devices.count, 2)
        XCTAssertEqual(n.sync?.devices.filter(\.byKey).map(\.isThis), [true])
        XCTAssertEqual(n.sync?.key, .ready)
    }

    func testTheOwnerHearsOfADeviceThatCameWithTheSecretKey() async throws {
        let store = try XCTUnwrap(UserDefaults(suiteName: "gluon-test-\(UUID())"))
        let (one, _, code) = try await withKey()
        let m = AppModel(one.transport(), store: store)
        await m.start()
        await m.refreshSync()
        XCTAssertNil(m.notice)
        let (two, n) = try await mac("two")
        try await n.enter(key: code, password: password)
        await eventually("told", ticking: [one, two]) {
            await m.refreshSync()
            return m.notice != nil
        }
        let new = try XCTUnwrap(m.sync?.devices.first(where: \.byKey))
        XCTAssertTrue(try XCTUnwrap(m.notice).contains(new.number))
        m.notice = nil
        await m.refreshSync()
        XCTAssertNil(m.notice, "once is enough")
    }

    func testANewSecretKeyEndsTheOldOneAndAWrongPasswordMakesNone() async throws {
        let (one, m, old) = try await withKey()
        let file = root.appending(path: "new.pdf")
        await assertThrows(.unlockFailed) { try await m.makeKey(password: "not the password", at: file, draw: { KeyPage.make($0) }, read: { KeyPage.code(in: $0) }, isShared: { _ in false }) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing that opens nothing is left")
        try await m.makeKey(password: password, at: file, draw: { KeyPage.make($0) }, read: { KeyPage.code(in: $0) }, isShared: { _ in false })
        await eventually("the new one alone", ticking: [one]) {
            await m.refreshSync()
            let boxes = await server.boxCount
            return m.sync?.key == .ready && boxes == 1
        }
        let (_, n) = try await mac("two")
        await assertThrows(.badSecretKey) { try await n.enter(key: old, password: password) }
        one.touch.owner = .no
        await assertThrows(.notConfirmed) { _ = try await m.showKey() }
    }

    func testARemovedMacIsShutOut() async throws {
        let (one, two) = try await both()
        await one.1.refreshSync()
        try await one.1.removeDevice(try XCTUnwrap(one.1.sync?.devices.first { !$0.isThis }))
        await eventually(ticking: [one.0, two.0]) {
            await two.1.refreshSync()
            return two.1.sync?.trouble == .syncShut
        }
        XCTAssertEqual(two.1.phase, .open)
        try await two.1.stopSync()
        await two.1.refreshSync()
        XCTAssertEqual(two.1.sync?.situation, .off)
    }

    // MARK: Two people

    /// Each with an own vault that syncs, and known to the other.
    private func people() async throws -> (one: (Rig, AppModel), two: (Rig, AppModel)) {
        let (one, two) = (try await mac("one"), try await mac("two"))
        try await one.1.startSync()
        try await two.1.startSync()
        let code = try await one.1.invitePerson()
        await assertThrows(.badSyncCode, "a person is no device") { _ = try await two.1.join(code: code) }
        let met = Task { try await one.1.meetPerson() }
        let there = try await two.1.joinPerson(code: code), here = try await met.value
        XCTAssertEqual(here, there)
        await assertThrows(.notFound, "nor do these digits let a device in") { try await one.1.admit() }
        try await two.1.keepPerson(name: "Dummy One")
        XCTAssertTrue(two.0.touch.texts.last!.contains("\(here.prefix(3)) \(here.dropFirst(3))"))
        XCTAssertTrue(two.0.touch.texts.last!.contains("Dummy One"))
        try await one.1.keepPerson(name: "Dummy Two")
        await eventually("met", ticking: [one.0, two.0]) { [one.1, two.1].allSatisfy { $0.sharing.people.first?.isIn == true } }
        return (one, two)
    }

    func testAVaultGoesToAnotherPersonWithAllThatComesIntoIt() async throws {
        let (one, two) = try await people()
        for t in ["Plan", "Diary"] { try await one.1.add(.login, login(t), request: UUID()) }
        let id = try await one.1.name(nil, "Work"), work = try XCTUnwrap(one.1.spaces.first { $0.id == id })
        await one.1.arrangeAsked(try XCTUnwrap(one.1.items.first { $0.title == "Plan" })) { $0.space = id }
        let person = try XCTUnwrap(one.1.sharing.people.first)
        XCTAssertEqual(one.1.sharing.possible(for: work), [person])
        one.0.touch.owner = .no
        await assertThrows(.notConfirmed) { try await one.1.share(work, with: person.id, .reads) }
        XCTAssertEqual(one.1.sharing.givenSpaces, [])
        one.0.touch.owner = .yes
        let asked = one.0.touch.texts.count
        try await one.1.share(work, with: person.id, .reads)
        XCTAssertEqual(one.0.touch.texts.count, asked + 1)
        XCTAssertEqual(one.0.touch.texts.last, PromptText.share(vault: "Work", with: "Dummy Two", .reads, programs: false))
        // The window looks again by itself, a moment after the answer.
        await eventually("shown", ticking: [one.0, two.0]) { one.1.sharing.given(work).map(\.role) == [.reads] }
        await eventually("arrived", ticking: [one.0, two.0]) { two.1.items.map(\.title) == ["Plan"] && two.1.spaces.last?.name == "Work" }
        let theirs = try XCTUnwrap(two.1.spaces.last), plan = try XCTUnwrap(two.1.items.first)
        XCTAssertTrue(theirs.isTheirs)
        XCTAssertEqual(plan.shelf.space, theirs.id)
        await eventually("no program may use it", ticking: [one.0, two.0]) { two.1.sharing.barred == [plan.id] && two.1.sharing.received(theirs)?.role == .reads }

        // What comes into it later goes there too. A reader changes nothing in it.
        try await one.1.add(.login, login("Server"), request: UUID())
        await one.1.arrangeAsked(try XCTUnwrap(one.1.items.first { $0.title == "Server" })) { $0.space = id }
        await eventually("the next one", ticking: [one.0, two.0]) { Set(two.1.items.map(\.title)) == ["Plan", "Server"] }
        XCTAssertFalse(two.1.sharing.mayChange(plan))
        XCTAssertFalse(two.1.sharing.takes(theirs))
        await assertThrows(.syncNotAllowed) { try await two.1.edit(plan, login("Plan", secret: "mine")) }

        // Whoever may change it can also put something into it.
        try await one.1.share(work, with: person.id, .changes, programs: true)
        await eventually("allowed", ticking: [one.0, two.0]) { two.1.sharing.takes(theirs) && two.1.sharing.barred.isEmpty }
        two.1.filter = .space(theirs)
        try await two.1.add(.login, login("From Two"), request: UUID())
        await eventually("from the other side", ticking: [one.0, two.0]) { one.1.items.first { $0.title == "From Two" }?.shelf.space == id }

        // Taking it back asks nothing, and what they have, they have.
        let before = one.0.touch.texts.count
        try await one.1.share(work, with: person.id, .none)
        XCTAssertEqual(one.0.touch.texts.count, before)
        await eventually("taken back", ticking: [one.0, two.0]) { one.1.sharing.givenSpaces.isEmpty && two.1.sharing.receivedSpaces.isEmpty }
        XCTAssertEqual(two.1.items.count, 3)
        await eventually("no program may use them", ticking: [one.0, two.0]) { two.1.sharing.barred == Set(two.1.items.map(\.id)) }
        XCTAssertEqual(one.1.items.count, 4)
    }

    func testOneItemGoesToAnotherPersonAndNothingElse() async throws {
        let (one, two) = try await people()
        try await one.1.add(.login, login("Shared", secret: "dummy-for-two"), request: UUID())
        try await one.1.add(.login, login("Private", secret: "dummy-for-one"), request: UUID())
        let item = try XCTUnwrap(one.1.items.first { $0.title == "Shared" }), person = try XCTUnwrap(one.1.sharing.people.first)
        one.0.touch.owner = .no
        await assertThrows(.notConfirmed) { try await one.1.share(item.id, with: person.id, .reads) }
        one.0.touch.owner = .yes
        try await one.1.share(item.id, with: person.id, .reads)
        XCTAssertTrue(one.0.touch.texts.last!.contains("Shared"))
        XCTAssertTrue(one.0.touch.texts.last!.contains("Dummy Two"))
        await eventually("arrived", ticking: [one.0, two.0]) { two.1.items.map(\.title) == ["Shared"] && two.1.sharing.received.first?.role == .reads }
        let there = try XCTUnwrap(two.1.items.first)
        two.1.selection = there.id
        try await two.1.reveal(.secret)
        XCTAssertEqual(two.1.revealed[.secret], "dummy-for-two")

        // What a reader changes stays with the reader, until they want the other version again.
        try await two.1.edit(there, login("Shared", secret: "mine"))
        await eventually("kept", ticking: [one.0, two.0]) { two.1.sync?.kept == [there.id] }
        try await two.1.follow(there.id)
        await eventually("followed", ticking: [one.0, two.0]) { two.1.sync?.kept == [] }
        two.1.selection = nil
        two.1.selection = there.id
        try await two.1.reveal(.secret)
        XCTAssertEqual(two.1.revealed[.secret], "dummy-for-two")

        // Programs there may use it once its owner says so, and that is part of the question.
        XCTAssertEqual(two.1.sharing.barred, [there.id])
        try await one.1.share(item.id, with: person.id, .reads, programs: true)
        XCTAssertEqual(one.0.touch.texts.last, PromptText.share(item, with: "Dummy Two", .reads, programs: true))
        await eventually("allowed", ticking: [one.0, two.0]) { two.1.sharing.barred.isEmpty && two.1.sharing.received.first?.programs == true }
        XCTAssertEqual(one.1.sharing.given.first?.programs, true)

        // Taking it back asks nothing.
        let asked = one.0.touch.texts.count
        try await one.1.share(item.id, with: person.id, .none)
        XCTAssertEqual(one.0.touch.texts.count, asked)
        await eventually("taken back", ticking: [one.0, two.0]) { one.1.sharing.given.isEmpty && two.1.sharing.received.isEmpty }
        XCTAssertEqual(two.1.items.count, 1, "what they have, they have")
        XCTAssertEqual(two.1.sharing.barred, [there.id])
        try await one.1.forget(person)
        await eventually("forgotten", ticking: [one.0]) { one.1.sharing.people.isEmpty }
        XCTAssertNil(one.1.sync?.sharing)
    }

    func testNobodyIsKnownWithoutAYesOrAName() async throws {
        let (one, two) = (try await mac("one"), try await mac("two"))
        await assertThrows(.syncNotAllowed, "needs sync") { _ = try await one.1.invitePerson() }
        try await one.1.startSync()
        try await two.1.startSync()
        let code = try await one.1.invitePerson()
        let met = Task { try await one.1.meetPerson() }
        _ = try await two.1.joinPerson(code: code)
        _ = try await met.value
        await assertThrows(.badRequest) { try await one.1.keepPerson(name: " ") }
        one.0.touch.owner = .no
        await assertThrows(.notConfirmed) { try await one.1.keepPerson(name: "Dummy") }
        await one.1.refreshSync()
        XCTAssertEqual(one.1.sharing, Sharing())
    }

    /// `TEST_RUNNER_GLUON_SYNC=https://… TEST_RUNNER_GLUON_RELAY=https://… apple/build.sh test -only-testing:GluonTests/SyncTests/testTheRealServers`
    /// leaves some sealed dummies there.
    func testTheRealServers() async throws {
        let e = ProcessInfo.processInfo.environment
        guard let sync = e["GLUON_SYNC"].flatMap(Pair.relay), let relay = e["GLUON_RELAY"].flatMap(Pair.relay) else { throw XCTSkip("no servers") }
        real = (SyncServer(sync), RelayMailbox(relay))
        let (one, two) = try await both()
        try await one.1.add(.login, login("Example", secret: "dummy-to-sync"), request: UUID())
        await eventually("synced", ticking: [one.0, two.0]) { two.1.items.map(\.title) == ["Example"] }
        two.1.selection = two.1.items.first?.id
        try await two.1.reveal(.secret)
        XCTAssertEqual(two.1.revealed[.secret], "dummy-to-sync")

        // Someone else gets this one item.
        let other = try await mac("other")
        try await other.1.startSync()
        let code = try await one.1.invitePerson()
        let met = Task { try await one.1.meetPerson() }
        let there = try await other.1.joinPerson(code: code), here = try await met.value
        XCTAssertEqual(here, there)
        try await other.1.keepPerson(name: "Dummy One")
        try await one.1.keepPerson(name: "Dummy Other")
        await eventually("met", ticking: [one.0, two.0, other.0]) { one.1.sharing.people.first?.isIn == true }
        try await one.1.share(try XCTUnwrap(one.1.items.first?.id), with: try XCTUnwrap(one.1.sharing.people.first?.id), .reads)
        await eventually("shared", ticking: [one.0, two.0, other.0]) { other.1.items.map(\.title) == ["Example"] }
    }

    func testABuildWithoutAServerSaysSo() async throws {
        let m = try await opened()
        await m.refreshSync()
        XCTAssertEqual(m.sync, SyncState(possible: false))
        await assertThrows(.notAllowed) { try await m.startSync() }
    }
}
