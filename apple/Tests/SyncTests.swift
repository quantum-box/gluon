import CryptoKit
import XCTest
@testable import GluonAgentCore
@testable import GluonCore
@testable import GluonPhoneLink

/// Behaves like `sync/worker.js`, in memory.
private actor FakeServer: SyncServing {
    struct Down: Error {}
    private struct Group {
        var messages: [Data] = []
        var access: [String: Character] = [:]
    }
    private var groups: [String: Group] = [:]
    private(set) var asked = 0
    private var down = false
    func set(down: Bool) { self.down = down }
    var all: Data { groups.values.flatMap(\.messages).reduce(Data(), +) }

    func ask(_ q: SyncQuestion) async throws -> (status: Int, body: Data) {
        asked += 1
        if down { throw Down() }
        var group = groups[q.group] ?? Group()
        defer { groups[q.group] = group }
        let pass = Data(stride(from: 0, to: q.pass.utf8.count, by: 2).map { i in
            let from = q.pass.index(q.pass.startIndex, offsetBy: i)
            return UInt8(q.pass[from..<q.pass.index(from, offsetBy: 2)], radix: 16)!
        })
        let may = group.access[SHA256.hash(data: pass).map { String(format: "%02x", $0) }.joined()]
        if may == nil, !group.access.isEmpty { return (403, Data()) }
        let at = Int(q.at)
        guard let post = q.send else {
            return (200, group.messages.dropFirst(at).reduce(into: Data()) { all, m in
                withUnsafeBytes(of: UInt32(m.count).bigEndian) { all.append(contentsOf: $0) }
                all.append(m)
            })
        }
        guard at == group.messages.count else { return (409, Data()) }
        var rest = post.body[...]
        while !rest.isEmpty {
            let n = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            group.messages.append(Data(rest.dropFirst(4).prefix(n)))
            rest = rest.dropFirst(4 + n)
        }
        if let list = post.access { group.access = Dictionary(uniqueKeysWithValues: list.split(separator: ",").map { (String($0.dropFirst(2)), $0.first!) }) }
        return (200, Data())
    }
}

private actor FakePost: Mailbox {
    struct Down: Error {}
    private(set) var letters: [Place: Data] = [:]
    private var down = false
    func set(down: Bool) { self.down = down }
    func put(_ letter: Data, at place: Place) throws {
        if down { throw Down() }
        letters[place] = letter
    }
    func take(at place: Place) throws -> Data? {
        if down { throw Down() }
        return letters[place]
    }
    func remove(at place: Place) throws { letters[place] = nil }
}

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
        for op: Op in [.syncState, .syncRequest, .syncAnswered, .syncStep, .syncInvite, .syncApplicant, .syncAdmit, .syncJoin, .syncJoined, .syncConfirm, .shareState, .shareGreet, .shareGreeted, .shareAnswer, .shareAnswered, .shareKeep] {
            await assertThrows(.notAllowed, "\(op)") { _ = try await background { try t.send(op.rawValue, [0x81, 1], nil) } }
        }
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

        // Taking it back asks nothing.
        let asked = one.0.touch.texts.count
        try await one.1.share(item.id, with: person.id, .none)
        XCTAssertEqual(one.0.touch.texts.count, asked)
        await eventually("taken back", ticking: [one.0, two.0]) { one.1.sharing.given.isEmpty && two.1.sharing.received.isEmpty }
        XCTAssertEqual(two.1.items.count, 1, "what they have, they have")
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
