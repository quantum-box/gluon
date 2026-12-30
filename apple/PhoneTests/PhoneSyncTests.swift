import GluonCore
import XCTest

/// This phone, and another device of the owner that does what a Mac does.
@MainActor final class PhoneSyncTests: PhoneCase {
    private let server = FakeServer()
    private let post = FakePost()

    /// The Mac's vault with its agent's side of sync, but without questions to its owner.
    private struct Mac {
        let vault: PhoneVault, session: UInt64
        let syncer: Syncer
        let me = UUID()
        @MainActor var ask: Syncer.Ask { { [vault, session] op, values in try await vault.pass(session, op, values) } }
        @MainActor func exchange() async {
            syncer.hurry()
            await syncer.flush(session, now: .now, ask)
        }
    }
    private func mac() async throws -> Mac {
        let vault = PhoneVault(Home(folder: place(), group: ""))
        _ = try await vault.look()
        _ = try await vault.bring(try backup(), .password(Self.onMac), newPassword: Self.onMac)
        _ = try await vault.unlock(password: Self.onMac)
        let m = Mac(vault: vault, session: await vault.current, syncer: Syncer(server, post, every: .milliseconds(5)))
        m.syncer.begin(m.session)
        _ = try await m.ask(.syncFound, [])
        await m.exchange()
        return m
    }
    /// The part that answers the Mac's questions.
    private final class Answers: Answering {
        var did: [String] = []
        func offer(_ code: String) async { did.append("offer " + code) }
        func takeUp() async { did.append("take up") }
        func withdraw() { if did.last?.hasPrefix("offer") == true { did.append("withdraw") } }
    }

    /// Some time passes on both.
    private func eventually(_ what: String, _ m: Mac, _ sync: PhoneSync, _ yes: () -> Bool) async throws {
        for _ in 0..<200 {
            if yes() { return }
            await m.exchange()
            sync.hurry()
            sync.tend()
            await sync.refresh()
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("still not: \(what)")
        throw CancellationError()
    }

    func testTheMacsItemsComeByThemselves() async throws {
        let mac = try await mac()
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let answers = Answers()
        sync.answering = answers
        let phone = VaultModel(home, sync: sync)
        await phone.appear()
        sync.hold("something else")
        XCTAssertNotNil(sync.problem)
        XCTAssertNil(sync.held)

        // The code comes first, and waits for the password.
        let code = SyncCode.both(try await mac.syncer.invite(.device, mac.me, mac.ask), "gluon-phone:1:x")
        async let there = mac.syncer.applicant(.device, mac.me, mac.ask)
        sync.hold(code)
        XCTAssertNil(sync.problem)
        await phone.startEmpty(password: "short")
        XCTAssertEqual(phone.step, .empty)
        XCTAssertNotNil(phone.problem)
        XCTAssertEqual(sync.held, code, "nobody has to scan again for that")
        await phone.startEmpty(password: Self.onPhone)
        XCTAssertEqual(phone.step, .open)
        XCTAssertTrue(phone.items.isEmpty)
        try await wait("the digits") { sync.digits != nil }
        XCTAssertNil(sync.held)
        let digits = try await there
        XCTAssertEqual(sync.digits, digits)
        XCTAssertNil(sync.problem)
        XCTAssertEqual(answers.did, ["offer " + code], "the Mac knows of it before the digits are there")
        await sync.confirm()
        XCTAssertEqual(answers.did, ["offer " + code, "take up"])
        XCTAssertNil(sync.digits)
        XCTAssertEqual(sync.state?.situation, .waiting)
        XCTAssertTrue(phone.items.isEmpty, "the Mac has not said yes")
        await mac.exchange()
        _ = try await mac.ask(.syncAdmit, [.number(3)])
        mac.syncer.part(mac.me)

        try await eventually("the items", mac, sync) { phone.items.count == 4 }
        XCTAssertEqual(phone.items.map(\.name), ["Deploy Token", "Example Bank", "GitHub", "Wi-Fi"])
        XCTAssertEqual(sync.state?.situation, .on)
        let secret = await phone.reveal(phone.items[2], .secret)
        XCTAssertEqual(secret, "dummy-GitHub-1")

        var new = Patch()
        (new.title, new.secret) = ("Added on the Mac", "dummy-new")
        let handle = await mac.vault.handle
        _ = try VaultClient(Direct(handle: XCTUnwrap(handle))).add(.init(number: mac.session), request: UUID(), .token, new)
        try await eventually("the new item", mac, sync) { phone.items.count == 5 }

        // Only the password is another one. The page has to notice, or it would go on showing the old one.
        let before = try XCTUnwrap(phone.items.first { $0.name == "Added on the Mac" })
        let theirs = try await mac.vault.items().first { $0.name == "Added on the Mac" }
        var other = Patch()
        other.secret = "dummy-other"
        try VaultClient(Direct(handle: XCTUnwrap(handle))).edit(.init(number: mac.session), XCTUnwrap(theirs), other)
        try await eventually("the new password", mac, sync) { phone.items.first { $0.id == before.id }.map { $0.revision != before.revision } == true }

        // It goes on after the app was away, and nothing is asked again.
        phone.lock()
        XCTAssertNil(sync.state)
        await phone.closing?.value
        await phone.appear()
        XCTAssertEqual(phone.step, .open)
        try await wait("the state") { sync.state?.situation == .on }

        await sync.leave()
        XCTAssertEqual(sync.state?.situation, .off)
        XCTAssertEqual(phone.items.count, 5)
        phone.lock()
        await phone.closing?.value
        await mac.vault.close()
    }

    func testACodeCanBeGivenUp() async throws {
        let mac = try await mac()
        let sync = PhoneSync(Syncer(server, post, every: .milliseconds(5)))
        let phone = VaultModel(home, sync: sync)
        await phone.appear()
        await phone.startEmpty(password: Self.onPhone)
        let answers = Answers()
        sync.answering = answers
        try await wait("the state") { sync.state?.situation == .off }
        await sync.join("something else")
        answers.did = []
        XCTAssertNotNil(sync.problem)
        XCTAssertNil(sync.digits)
        let code = try await mac.syncer.invite(.device, mac.me, mac.ask)
        let reading = Task { await sync.join(code) } // the Mac does not look
        try await wait("it reads") { sync.working }
        sync.cancel()
        await reading.value
        XCTAssertFalse(sync.working)
        XCTAssertNil(sync.problem)
        XCTAssertNil(sync.digits)
        XCTAssertEqual(answers.did, ["offer " + code, "withdraw"])
        await sync.confirm()
        XCTAssertNotEqual(sync.state?.situation, .waiting)
        phone.lock()
        await phone.closing?.value
        await mac.vault.close()
    }
}
