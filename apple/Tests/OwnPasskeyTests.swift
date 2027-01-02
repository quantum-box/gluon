import AppKit
import CryptoKit
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// Stays when the agent goes, as the keychain does.
@MainActor final class FakeBox: BoxKeeping {
    var box: Data?
    func load() -> Data? { box }
    func save(_ b: Data) { box = b }
    func remove() { box = nil }
}

/// As macOS and its Passwords app.
@MainActor final class FakePasskeys: PasskeySheet {
    private(set) var all: [Data: SymmetricKey] = [:]
    private(set) var domains: [String] = []
    var fails: Failure?
    /// Happens while macOS asks for the passkey.
    var meanwhile: (@MainActor () async -> Void)?

    func make(for domain: String) async throws -> Data {
        domains.append(domain)
        if let fails { throw fails }
        let name = Data(UUID().uuidString.utf8)
        all[name] = SymmetricKey(size: .bits256)
        return name
    }
    func answer(of passkey: Data, for domain: String, to salt: Data) async throws -> Data {
        domains.append(domain)
        await meanwhile?()
        if let fails { throw fails }
        guard let key = all[passkey] else { throw Failure.passkeyUnavailable }
        return Data(HMAC<SHA256>.authenticationCode(for: salt, using: key))
    }
    /// Another one answers under the same name.
    func swap() { for name in all.keys { all[name] = SymmetricKey(size: .bits256) } }
}

/// The passkey that opens Gluon itself. See docs/adr/0016-passkey.md.
@MainActor final class OwnPasskeyTests: RigCase {
    private let domain = "gluon.example.com"
    private let box = FakeBox()
    private let passkeys = FakePasskeys()
    private var asked = false

    /// As after a restart of the Mac, if there was a vault before.
    private func start() async -> AppModel {
        let m = AppModel(newRig(own: OwnPasskeys(domain, box)).transport())
        (m.readingTime, m.passkeys) = (.zero, passkeys)
        await m.start()
        return m
    }
    private func added() async throws -> AppModel {
        let m = await start()
        try await m.create(password: password)
        try await m.add(.login, login("Example"), request: UUID())
        try await m.addOwnPasskey(password: password)
        return m
    }

    func testItOpensTheVaultAfterARestartAndThenTouchIDWorksToo() async throws {
        var m = try await added()
        XCTAssertNotNil(m.ownPasskey.asks)
        XCTAssertEqual(rig.touch.texts, [], "the password and macOS have asked already")
        m = await start()
        XCTAssertEqual(m.phase, .locked)
        XCTAssertFalse(m.touchID)
        XCTAssertNotNil(m.ownPasskey.asks, "also known to a locked vault")
        try await m.unlockByPasskey()
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(m.items.map(\.title), ["Example"])
        XCTAssertFalse(m.openedByCode)
        XCTAssertEqual(Set(passkeys.domains), [domain])
        try await m.add(.login, login("Later"), request: UUID())
        await m.locked()
        await m.refreshTouchID()
        XCTAssertTrue(m.touchID)
        try await m.unlockByTouch()
        XCTAssertEqual(m.items.count, 2)
        // The password is as good as before.
        await m.locked()
        try await m.unlock(.password(password))
    }

    func testOnlyThePasswordAddsOne() async throws {
        let m = await start()
        try await m.create(password: password)
        await assertThrows(.unlockFailed) { try await m.addOwnPasskey(password: other) }
        XCTAssertEqual(passkeys.domains, [], "macOS is not even asked")
        for f in [Failure.notConfirmed, .passkeyUseless] {
            passkeys.fails = f
            await assertThrows(f) { try await m.addOwnPasskey(password: password) }
        }
        passkeys.fails = nil
        passkeys.meanwhile = { await m.locked() }
        await assertThrows(.sessionExpired) { try await m.addOwnPasskey(password: password) }
        XCTAssertNil(box.box)
        await m.refreshOwnPasskey()
        XCTAssertNil(m.ownPasskey.asks)
        await assertThrows(.passwordNeeded) { try await m.unlockByPasskey() }
    }

    func testOneThatWasCancelledIsNotKept() async throws {
        let m = await start()
        try await m.create(password: password)
        let adding = Task { try await m.addOwnPasskey(password: password) }
        passkeys.meanwhile = { adding.cancel() }
        do {
            try await adding.value
            XCTFail("it was added")
        } catch { XCTAssertEqual(error as? Failure, .notConfirmed) }
        XCTAssertNil(box.box)
        XCTAssertEqual(m.phase, .open)
        passkeys.meanwhile = nil
        try await m.addOwnPasskey(password: password)
        XCTAssertNotNil(box.box)
    }

    /// macOS's second question was once put on the window of its first, which was closing, and both went away.
    func testASecondQuestionWaitsUntilTheFirstIsGone() async throws {
        func window() -> NSWindow {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            return w
        }
        let (own, first) = (window(), window())
        own.orderFront(nil)
        defer { own.close() }
        own.beginSheet(first, completionHandler: nil)
        let second = Task { try await SystemPasskeys.settled(own); self.asked = true }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(asked)
        own.endSheet(first)
        first.orderOut(nil)
        try await second.value
        XCTAssertNil(own.attachedSheet)
        // Who gives up meanwhile is not kept waiting.
        own.beginSheet(first, completionHandler: nil)
        let stopped = Task { try await SystemPasskeys.settled(own) }
        stopped.cancel()
        await assertThrows(.notConfirmed) { try await stopped.value }
        own.endSheet(first)
        first.orderOut(nil)
    }

    func testAnotherPasskeyOrNoneOpensNothing() async throws {
        let m = try await added()
        await m.locked()
        passkeys.fails = .notConfirmed
        await assertThrows(.notConfirmed) { try await m.unlockByPasskey() }
        passkeys.fails = nil
        passkeys.swap()
        await assertThrows(.unlockFailed) { try await m.unlockByPasskey() }
        XCTAssertEqual(m.phase, .locked)
        XCTAssertNotNil(box.box, "a wrong one does not take the right one away")
        // A lock meanwhile counts more than the answer.
        passkeys.meanwhile = { await m.locked() }
        await assertThrows(.sessionExpired) { try await m.unlockByPasskey() }
    }

    func testItCanBeTakenAwayAndEndsWithTheVault() async throws {
        var m = try await added()
        try await m.removeOwnPasskey()
        XCTAssertNil(box.box)
        XCTAssertNil(m.ownPasskey.asks)
        try await m.addOwnPasskey(password: password)
        let kept = box.box
        try FileManager.default.removeItem(at: root.appending(path: "vault"))
        m = await start()
        XCTAssertEqual(m.phase, .new)
        try await m.create(password: password)
        box.box = kept
        await m.refreshOwnPasskey()
        XCTAssertNil(m.ownPasskey.asks, "it is for another vault")
        XCTAssertNil(box.box)
    }

    func testGluonDoesNotKeepItsOwnPasskey() async throws {
        let m = try await added()
        let c = FillClient(rig.transport(as: .autofill))
        func make(_ site: String) async throws {
            let n = FillClient.NewPasskey(site: site, userName: "Mac", userHandle: Data([1]), excluded: [], algorithms: [-7])
            _ = try await background { try c.create(n) }
        }
        await assertThrows(.passkeyNotPossible) { try await make(self.domain) }
        XCTAssertEqual(rig.touch.texts, [])
        try await make("example.com")
        await m.locked()
    }

    func testABuildWithoutADomainHasNone() async throws {
        XCTAssertNil(OwnPasskeys("", box))
        XCTAssertNil(OwnPasskeys(nil, box))
        let m = try await opened()
        m.passkeys = passkeys
        await m.refreshOwnPasskey()
        XCTAssertEqual(m.ownPasskey, OwnPasskey())
        await assertThrows(.notAllowed) { try await m.addOwnPasskey(password: password) }
        // Nor does the agent pass on what only it may ask.
        let raw = rig.transport()
        for op in [AgentOp.ownPasskeyNew.rawValue, AgentOp.ownPasskeyKeep.rawValue, Op.ownPasskeyNew.rawValue, Op.ownPasskeyKeep.rawValue, Op.ownPasskeyWanted.rawValue, Op.unlockOwnPasskey.rawValue] {
            await assertThrows(.notAllowed) { _ = try await background { try raw.send(op, [0x80], nil) } }
        }
        await assertThrows(.passwordNeeded) { _ = try await background { try VaultClient(raw).unlockByPasskey(Data(repeating: 1, count: 32)) } }
    }
}
