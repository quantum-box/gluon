import AuthenticationServices
import CryptoKit
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// A site as WebAuthn describes it. Shares nothing with the code that makes passkeys: its own reader, and
/// Apple's P-256 instead of ours.
struct Site256 {
    struct Bad: Error { let why: String }
    let rp: String
    let credential: Data
    let key: P256.Signing.PublicKey

    /// Reads a registration. Demands exactly one form.
    init(_ rp: String, credential: Data, attestation: Data) throws {
        var a = Bytes(attestation)
        guard try a.head(5) == 3, try a.text() == "fmt", try a.text() == "none", try a.text() == "attStmt", try a.head(5) == 0, try a.text() == "authData"
        else { throw Bad(why: "attestation") }
        var d = Bytes(try a.bytes())
        guard a.rest.isEmpty else { throw Bad(why: "more after the attestation") }
        // User present, user verified, may be copied, is copied, a credential follows.
        try Self.check(try d.take(37), rp, flags: 0x5d)
        guard try d.take(16) == Data(count: 16), try d.take(2) == Data([0, 32]), try d.take(32) == credential else { throw Bad(why: "credential") }
        guard try d.take(10) == Data([0xa5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 0x20]) else { throw Bad(why: "not ES256") }
        let x = try d.take(32)
        guard try d.take(3) == Data([0x22, 0x58, 0x20]) else { throw Bad(why: "y") }
        key = try .init(x963Representation: Data([4]) + x + (try d.take(32)))
        guard d.rest.isEmpty else { throw Bad(why: "more after the key") }
        (self.rp, self.credential) = (rp, credential)
    }

    /// Whether this signs in here, for this very request.
    func accepts(_ s: FillClient.Signed, hash: Data) -> Bool {
        guard s.credential == credential, s.authenticatorData.count == 37, (try? Self.check(s.authenticatorData, rp, flags: 0x1d)) != nil,
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: s.signature) else { return false }
        return key.isValidSignature(signature, for: s.authenticatorData + hash)
    }

    private static func check(_ d: Data, _ rp: String, flags: UInt8) throws {
        guard Data(d.prefix(32)) == Data(SHA256.hash(data: Data(rp.utf8))), Data(d.dropFirst(32)) == Data([flags, 0, 0, 0, 0]) else { throw Bad(why: "site, flags or count") }
    }

    private struct Bytes {
        var rest: Data
        init(_ d: Data) { rest = d }
        mutating func take(_ n: Int) throws -> Data {
            guard rest.count >= n else { throw Bad(why: "too short") }
            defer { rest = Data(rest.dropFirst(n)) }
            return Data(rest.prefix(n))
        }
        mutating func head(_ major: UInt8) throws -> Int {
            let b = try take(1)[0]
            guard b >> 5 == major else { throw Bad(why: "another kind") }
            if b & 31 < 24 { return Int(b & 31) }
            guard b & 31 == 24 else { throw Bad(why: "size") }
            return Int(try take(1)[0])
        }
        mutating func text() throws -> String { String(decoding: try take(try head(3)), as: UTF8.self) }
        mutating func bytes() throws -> Data { try take(try head(2)) }
    }
}

@MainActor final class PasskeyTests: RigCase {
    private nonisolated static let hash = Data(repeating: 7, count: 32)
    private func client(_ p: Program = .autofill) -> FillClient { FillClient(rig.transport(as: p)) }
    private func new(_ site: String = "example.com", _ user: String = "me", _ handle: String = "one", excluded: [Data] = [], algorithms: [Int] = [-257, -7]) -> FillClient.NewPasskey {
        .init(site: site, userName: user, userHandle: Data(handle.utf8), excluded: excluded, algorithms: algorithms)
    }
    private func login(_ site: String = "example.com", allowed: [Data] = [], hash: Data = hash) -> FillClient.Login { .init(site: site, hash: hash, allowed: allowed) }
    private func create(_ n: FillClient.NewPasskey) async throws -> Site256 {
        let c = client()
        let r = try await background { try c.create(n) }
        return try Site256(n.site, credential: r.credential, attestation: r.attestation)
    }
    private func signIn(_ l: FillClient.Login, _ choice: FillClient.Choice? = nil) async throws -> FillClient.Signed {
        let c = client()
        return try await background { try c.signIn(l, with: choice) }
    }
    private func find(_ l: FillClient.Login, _ p: Program = .autofill) async throws -> (ready: Ready, choices: [FillClient.Choice]) {
        let c = client(p)
        return try await background { try c.passkeys(for: l) }
    }
    /// The vault never even began to.
    private func assertNothingDone(_ why: String = "", _ ops: [Op] = [.passkeySign, .passkeyCreate], line: UInt = #line) {
        XCTAssertEqual(rig.engine.done.withLock { $0.filter(ops.contains) }, [], why, line: line)
    }
    private func forgetWhatWasDone() {
        rig.engine.done.withLock { $0 = [] }
    }
    private func lock(_ m: AppModel) async {
        m.lock()
        await m.refreshTouchID()
    }
    /// Past the agent, as nothing else can change an item while a question is open.
    private func behindTheAgent(_ op: Op, _ values: @escaping @Sendable (Value) -> [Value]) async throws {
        let (t, engine) = (rig.transport(), rig.engine)
        try await background {
            let look = try VaultClient(t).look(again: false)
            let m = try Message(list: values(.number(try XCTUnwrap(look.open).number)))
            _ = try RustVault().call(engine.handle.withLock { $0 }, op, m)
        }
    }
    private let from = "ブラウザなど（Macの自動入力）から、"

    func testASiteAcceptsWhatItRegisteredAlsoAfterTheMacStopped() async throws {
        let m = try await opened()
        let site = try await create(new())
        XCTAssertEqual(rig.touch.texts, ["\(from)example.comのユーザー名「me」のパスキーを作り、新しい項目として保存"])
        for n in 0..<20 as Range<UInt8> { // the length of a signature depends on its value
            let hash = Data(repeating: n, count: 32)
            let s = try await signIn(login(allowed: n % 2 == 0 ? [] : [site.credential], hash: hash))
            XCTAssertEqual(s.userHandle, Data("one".utf8))
            XCTAssertTrue(site.accepts(s, hash: hash))
            XCTAssertFalse(site.accepts(s, hash: Self.hash + [0]), "another request")
        }
        XCTAssertEqual(rig.touch.texts.count, 21, "each one asks")
        XCTAssertEqual(rig.touch.texts.last, "\(from)example.comに、「example.com」（ユーザー名「me」）のパスキーでログイン")

        // The window shows it, and that it can now be lost.
        await eventually { m.items.count == 1 }
        XCTAssertEqual(m.items[0].passkeys, [.init(site: "example.com", user: "me")])
        XCTAssertEqual(m.items[0].sites, [], "no page may get anything else from this item")
        XCTAssertEqual(m.items[0].username, "me")

        let after = AppModel(newRig().transport())
        await after.start()
        try await after.unlock(.password(password))
        let s = try await signIn(login(allowed: [site.credential]))
        XCTAssertTrue(site.accepts(s, hash: Self.hash))
    }

    func testNothingIsMadeOrSignedWithoutAYes() async throws {
        _ = try await opened()
        let site = try await create(new())
        forgetWhatWasDone()
        for owner in [FakeTouch.Owner.no, .wrongFinger] {
            rig.touch.owner = owner
            // The last one would be refused after a yes. Without one, nobody may see a difference.
            for n in [new("example.net"), new(), new(excluded: [site.credential])] {
                await assertThrows(.notConfirmed, "\(owner)") { _ = try await self.create(n) }
                rig.clock.advance(Gate.cancelWindow) // so that this is not taken for a flood
            }
            await assertThrows(.notConfirmed) { _ = try await self.signIn(self.login()) }
            rig.clock.advance(Gate.cancelWindow)
        }
        XCTAssertEqual(rig.touch.texts.count, 9)
        assertNothingDone()
    }

    func testNothingIsMadeOrSignedIfSomethingHappensInBetween() async throws {
        let m = try await opened()
        _ = try await create(new())
        await eventually { m.items.count == 1 }
        let (rig, one) = (rig!, m.items[0])
        forgetWhatWasDone()
        rig.touch.answersLate = true
        let all: [@MainActor () async throws -> Void] = [{ _ = try await self.create(self.new("example.net")) }, { _ = try await self.signIn(self.login()) }]
        for act in all {
            rig.touch.meanwhile = { rig.clock.advance(.seconds(30)) }
            await assertThrows(.notConfirmed, "too late", act)
            rig.touch.meanwhile = { rig.agent.lock() }
            await assertThrows(.sessionExpired, "locked", act)
            rig.touch.meanwhile = nil
            await eventually { m.phase == .locked }
            try await m.unlock(.password(password))
            rig.touch.meanwhile = {
                rig.touch.meanwhile = nil
                rig.agent.lock()
                await self.eventually { m.phase == .locked }
                try await m.unlock(.password(password))
            }
            await assertThrows(.sessionExpired, "another session", act)
            rig.clock.advance(Gate.unansweredWindow) // so that this is not taken for a flood
        }
        rig.touch.meanwhile = {
            var p = Patch()
            p.title = "Renamed"
            let patch = p.value
            try await self.behindTheAgent(.edit) { [$0, .bytes(Data(count: 16)), .bytes(one.id), .bytes(one.revision), patch] }
        }
        await assertThrows(.revisionConflict, "edited") { _ = try await self.signIn(self.login()) }
        assertNothingDone()
    }

    /// The window looks at its list because of the new passkey. The owner did not ask for that, so it must not
    /// turn away the owner's password.
    func testAnUnlockIsNotTurnedAwayWhileTheListIsComing() async throws {
        let m = try await opened(), hold = Hold(rig, .list)
        _ = try await create(new())
        await fulfillment(of: [hold.reached], timeout: 10)
        rig.agent.lock()
        await eventually { m.phase == .locked }
        let unlocking = Task { try await m.unlock(.password(password)) }
        try await Task.sleep(for: .milliseconds(200))
        hold.release()
        try await unlocking.value
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(m.items.count, 1)
    }

    /// The question said that there would be a new item. Meanwhile there is one already.
    func testAPasskeyThatAppearsDuringTheQuestionIsNotDoubled() async throws {
        let m = try await opened()
        rig.touch.meanwhile = {
            try await self.behindTheAgent(.passkeyCreate) {
                [$0, .number(0), .text("example.com"), .text("me"), .bytes(Data("one".utf8)), .list([]), .list([.number(7)]), .list([])]
            }
        }
        await assertThrows(.revisionConflict) { _ = try await self.create(self.new()) }
        await eventually { m.items.count == 1 }
        rig.touch.meanwhile = nil
        _ = try await create(new())
        XCTAssertEqual(m.items.count, 1)
    }

    /// The site has never seen the first one, or Safari gave up before it could.
    func testALostAnswerIsGivenAgain() async throws {
        let m = try await opened()
        let rig = rig!
        for (n, lose) in [{ rig.dropConnections() }, { rig.agent.lock() }].enumerated() as EnumeratedSequence<[@MainActor @Sendable () -> Void]> {
            let user = "user\(n)"
            rig.engine.after.withLock { $0 = { if $0 == .passkeyCreate { DispatchQueue.main.sync { MainActor.assumeIsolated(lose) } } } }
            await assertThrows(n == 0 ? .unreachable : .sessionExpired) { _ = try await self.create(self.new("example.com", user)) }
            rig.engine.after.withLock { $0 = nil }
            if n == 0 {
                await eventually { m.losses == 1 } // told later, it would empty the window again
                await m.start()
            } else {
                await eventually { m.phase == .locked }
                try await m.unlock(.password(password))
            }
            XCTAssertEqual(m.items.count, n + 1, "it was saved")
            let site = try await create(new("example.com", user))
            XCTAssertEqual(rig.touch.texts.last, "\(from)example.comのユーザー名「\(user)」のパスキーを登録。少し前に「example.com」（ユーザー名「\(user)」）に保存したものを、鍵を変えずにもう一度使用")
            let s = try await signIn(login(allowed: [site.credential]))
            XCTAssertTrue(site.accepts(s, hash: Self.hash))
            let r = try await find(login())
            XCTAssertEqual(r.choices.count, n + 1, "and no second one")
        }
    }

    /// The site may have revoked it because its key leaked.
    func testAUsedOrOlderPasskeyIsReplacedByANewKey() async throws {
        let m = try await opened()
        let first = try await create(new())
        _ = try await signIn(login())
        let second = try await create(new())
        XCTAssertEqual(rig.touch.texts.last, "\(from)example.comのユーザー名「me」のパスキーを作り、新しい項目として保存")
        XCTAssertNotEqual(first.key.rawRepresentation, second.key.rawRepresentation, "it was used")
        rig.clock.advance(.seconds(299))
        let same = try await create(new())
        XCTAssertEqual(same.key.rawRepresentation, second.key.rawRepresentation)
        rig.clock.advance(.seconds(1))
        let third = try await create(new())
        XCTAssertNotEqual(third.key.rawRepresentation, second.key.rawRepresentation, "it is too old")
        await eventually { m.items.count == 3 }
        for site in [first, second, third] {
            let s = try await signIn(login(allowed: [site.credential]))
            XCTAssertTrue(site.accepts(s, hash: Self.hash), "and none was lost")
        }
    }

    /// The site must not hear that there is one when there is none any more.
    func testAnExcludedPasskeyThatGoesDuringTheQuestionIsNotToldOf() async throws {
        let m = try await opened()
        let site = try await create(new())
        await eventually { m.items.count == 1 }
        let one = m.items[0]
        var p = Patch()
        p.title = "Renamed"
        let patch = p.value
        rig.touch.meanwhile = { try await self.behindTheAgent(.edit) { [$0, .bytes(Data(count: 16)), .bytes(one.id), .bytes(one.revision), patch] } }
        await assertThrows(.revisionConflict) { _ = try await self.create(self.new(excluded: [site.credential])) }
        await m.start()
        let changed = try XCTUnwrap(m.items.first)
        rig.touch.meanwhile = { try await self.behindTheAgent(.delete) { [$0, .bytes(Data(repeating: 1, count: 16)), .bytes(changed.id), .bytes(changed.revision)] } }
        await assertThrows(.notFound) { _ = try await self.create(self.new(excluded: [site.credential])) }
    }

    func testWhatCannotBeSavedIsNotGivenOut() async throws {
        let m = try await opened()
        for f in [Failure.notCommitted, .indeterminate, .anchorPending] {
            rig.engine.lying.withLock { $0[.passkeyCreate] = f }
            await assertThrows(.openGluon, "\(f)") { _ = try await self.create(self.new("example.com", "\(f)")) }
        }
        XCTAssertEqual(m.phase, .open)
    }

    func testAnExcludedPasskeyIsToldOnlyAfterAYes() async throws {
        _ = try await opened()
        let site = try await create(new())
        forgetWhatWasDone()
        await assertThrows(.alreadyExists) { _ = try await self.create(self.new("example.com", "you", "two", excluded: [Data(count: 32), site.credential])) }
        XCTAssertEqual(rig.touch.texts.last, "\(from)example.comのユーザー名「you」のパスキーは作らず、同じサイトのパスキーが「example.com」（ユーザー名「me」）にもうあると、サイトに返答")
        assertNothingDone()
        // Another site that asks about it gets a new one, like everybody.
        _ = try await create(new("example.net", excluded: [site.credential]))
        XCTAssertEqual(rig.touch.texts.last, "\(from)example.netのユーザー名「me」のパスキーを作り、新しい項目として保存")
    }

    func testOnlyTheSiteItWasMadeForCanUseIt() async throws {
        _ = try await opened()
        let site = try await create(new())
        let mine = try await find(login()).choices
        XCTAssertEqual(mine.map(\.passkey), [site.credential])
        let asked = rig.touch.texts.count
        forgetWhatWasDone()
        for rp in ["www.example.com", "com", "example.net"] {
            let r = try await find(login(rp))
            XCTAssertEqual(r.ready, .nothing)
            for choice in [nil, mine[0]] { await assertThrows(.notFound, rp) { _ = try await self.signIn(self.login(rp), choice) } }
        }
        for rp in ["", "Example.com", "example.com.", "https://example.com", "127.0.0.1", "ex\u{430}mple.com"] {
            await assertThrows(.badPage, rp) { _ = try await self.find(self.login(rp)) }
            await assertThrows(.badPage, rp) { _ = try await self.signIn(self.login(rp), mine[0]) }
            await assertThrows(.badPage, rp) { _ = try await self.create(self.new(rp)) }
        }
        await assertThrows(.notFound, "the site does not take it") { _ = try await self.signIn(self.login(allowed: [Data(count: 32)]), mine[0]) }
        XCTAssertEqual(rig.touch.texts.count, asked, "nobody is asked in vain")
        assertNothingDone()
    }

    func testTheOwnerChoosesAmongSeveral() async throws {
        _ = try await opened()
        let (me, you) = (try await create(new()), try await create(new("example.com", "you", "two")))
        await assertThrows(.chooseOne) { _ = try await self.signIn(self.login()) }
        let r = try await find(login())
        XCTAssertEqual(Set(r.choices.map(\.username)), ["me", "you"])
        for (site, user) in [(me, "me"), (you, "you")] {
            let s = try await signIn(login(), r.choices.first { $0.username == user })
            XCTAssertTrue(site.accepts(s, hash: Self.hash))
            XCTAssertTrue(try XCTUnwrap(rig.touch.texts.last).contains("（ユーザー名「\(user)」）"))
            let only = try await signIn(login(allowed: [site.credential]))
            XCTAssertTrue(site.accepts(only, hash: Self.hash), "the site's own list leaves one")
        }
        XCTAssertEqual(rig.touch.offered, [])
    }

    func testALockedVaultIsOpenedByOneYesAndTheAccountNeedsAnother() async throws {
        let m = try await opened()
        let site = try await create(new())
        await lock(m)
        for rp in ["example.com", "nowhere.test"] {
            let r = try await find(login(rp))
            XCTAssertEqual(r.ready, .locked, "a locked vault does not say what it holds")
            XCTAssertEqual(r.choices, [])
        }
        let asked = rig.touch.texts.count
        // What can never work does not open anything.
        for n in [new(algorithms: [-257, -8]), new(algorithms: []), new(algorithms: [7]), new("example.com", "me", "")] {
            await assertThrows(.passkeyNotPossible) { _ = try await self.create(n) }
        }
        XCTAssertEqual(rig.touch.texts.count, asked)
        let s = try await signIn(login())
        XCTAssertTrue(site.accepts(s, hash: Self.hash))
        XCTAssertEqual(rig.touch.texts.suffix(2), [
            "\(from)example.comにパスキーでログインするため、保管庫のロックを解除（この後、もう一度確認します）",
            "\(from)example.comに、「example.com」（ユーザー名「me」）のパスキーでログイン",
        ])
        await eventually { m.phase == .open }
        await lock(m)
        _ = try await create(new("example.net"))
        XCTAssertEqual(rig.touch.texts.suffix(2), [
            "\(from)example.netのパスキーを作るため、保管庫のロックを解除（この後、もう一度確認します）",
            "\(from)example.netのユーザー名「me」のパスキーを作り、新しい項目として保存",
        ])
        // The first yes alone gives nothing.
        await eventually { m.phase == .open }
        await lock(m)
        forgetWhatWasDone()
        rig.touch.meanwhile = { [touch = rig.touch] in if touch.texts.last?.contains("ロックを解除") == false { touch.owner = .no } }
        await assertThrows(.notConfirmed) { _ = try await self.signIn(self.login()) }
        assertNothingDone()
        rig.touch.meanwhile = nil
        rig.touch.fingers = nil
        await eventually { m.phase == .open }
        m.lock()
        await eventually { self.rig.engine.done.withLock { $0.last } == .lock }
        let r = try await find(login())
        XCTAssertEqual(r.ready, .openGluon)
        await assertThrows(.openGluon) { _ = try await self.create(self.new("example.org")) }
    }

    func testNamesCannotWriteTheQuestion() async throws {
        _ = try await opened()
        _ = try await create(new("example.com", "a\u{202e}」に。「b\n"))
        XCTAssertEqual(rig.touch.texts, ["\(from)example.comのユーザー名「a』に。『b」のパスキーを作り、新しい項目として保存"])
        let r = try await find(login())
        XCTAssertEqual(r.choices.map(\.username), ["a』に。『b"])
        _ = try await create(new("example.net", ""))
        XCTAssertEqual(rig.touch.texts.last, "\(from)example.netの名前のないアカウントのパスキーを作り、新しい項目として保存")
    }

    // MARK: Nobody else, and nothing else

    private func send(_ t: XPCTransport, _ op: UInt32, _ values: [Value]) async throws {
        try await background {
            var bytes = [UInt8]()
            Value.list(values).write(to: &bytes)
            _ = try t.send(op, bytes, nil)
        }
    }

    func testChromeAndTheWindowCannotAsk() async throws {
        let m = try await opened()
        _ = try await create(new())
        let look = try await background { [t = rig.transport()] in try VaultClient(t).look(again: false) }
        let s = Value.number(try XCTUnwrap(look.open).number)
        let asked = rig.touch.texts.count
        forgetWhatWasDone()
        for op in [FillOp.findPasskeys, .signIn, .createPasskey] {
            for p in [Program.chromeHost, .app] {
                for values in [[], [.text("example.com"), .list([])]] as [[Value]] {
                    await assertThrows(.notAllowed, "\(p) \(op)") { try await self.send(self.rig.transport(as: p), op.rawValue, values) }
                }
            }
        }
        for op in [Op.passkeyCheck, .passkeyMatch, .passkeySign, .passkeyPlan, .passkeyCreate] {
            await assertThrows(.notAllowed, "\(op)") { try await self.send(self.rig.transport(), op.rawValue, [s, .text("example.com"), .list([])]) }
        }
        XCTAssertEqual(rig.touch.texts.count, asked)
        assertNothingDone("", [.passkeySign, .passkeyCreate, .passkeyMatch, .passkeyPlan])
        XCTAssertEqual(m.phase, .open)
    }

    func testMessagesInAnyOtherFormAreRefused() async throws {
        _ = try await opened()
        _ = try await create(new())
        let one = try await find(login()).choices[0]
        let asked = rig.touch.texts.count
        forgetWhatWasDone()
        let (site, none, hash) = (Value.text("example.com"), Value.list([]), Value.bytes(Self.hash))
        let key = Value.list([.bytes(one.item), .bytes(try XCTUnwrap(one.passkey))])
        let (handle, es256) = (Value.bytes(Data("h".utf8)), Value.list([.number(7)]))
        let bad: [(FillOp, [Value])] = [
            (.findPasskeys, []), (.findPasskeys, [site]), (.findPasskeys, [site, site]), (.findPasskeys, [site, .list([site])]), (.findPasskeys, [hash, none]),
            (.signIn, [site, hash, none]), (.signIn, [site, .text("x"), none, none]), (.signIn, [site, hash, none, key]),
            (.signIn, [site, hash, none, .list([key, key])]), (.signIn, [site, hash, none, .list([.list([.bytes(one.item)])])]),
            (.signIn, [site, .bytes(Data(count: 31)), none, none]), (.signIn, [site, .bytes(Data(count: 33)), none, .list([key])]),
            (.createPasskey, [site, site, handle, none]), (.createPasskey, [site, handle, handle, none, es256]), (.createPasskey, [site, site, handle, .list([site]), es256]),
            (.createPasskey, [site, site, .bytes(Data(count: 65)), none, es256]), (.createPasskey, [site, site, handle, none, none, none]),
        ]
        let t = rig.transport(as: .autofill)
        for (n, (op, values)) in bad.enumerated() { await assertThrows(.badRequest, "\(op) \(n)") { try await self.send(t, op.rawValue, values) } }
        XCTAssertEqual(rig.touch.texts.count, asked)
        assertNothingDone()
    }

    func testLosingAPasskeyIsSpeltOut() async throws {
        let m = try await opened()
        _ = try await create(new())
        await eventually { m.items.count == 1 }
        var p = Patch()
        p.title = "Renamed"
        try await m.edit(m.items[0], p)
        _ = try await signIn(login())
        XCTAssertTrue(try XCTUnwrap(rig.touch.texts.last).contains("「Renamed」（ユーザー名「me」）のパスキーで"), "it survives an edit")
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.delete(m.items[0]) }
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「Renamed」（ユーザー名「me」）を削除（パスキー1件も消えます）")
        rig.touch.owner = .yes
        (p.title, p.removedPasskeys) = (nil, [0])
        try await m.edit(m.items[0], p)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「Renamed」（ユーザー名「me」）を変更（パスキーを削除: example.comの「me」）")
        await assertThrows(.notFound) { _ = try await self.signIn(self.login()) }
        await assertThrows(.notFound) { try await m.edit(m.items[0], p) }
    }
}

/// The extension's part, from what macOS calls to what it gets back.
@MainActor final class PasskeySheetTests: RigCase {
    private typealias ID = ASCredentialServiceIdentifier
    private final class Context: ASCredentialProviderExtensionContext {
        var ends: [ASExtensionError.Code] = []
        var made: [ASPasskeyRegistrationCredential] = []
        var signed: [ASPasskeyAssertionCredential] = []
        var passwords: [ASPasswordCredential] = []
        override func cancelRequest(withError error: any Error) { ends.append((error as? ASExtensionError)?.code ?? .failed) }
        override func completeRegistrationRequest(using c: ASPasskeyRegistrationCredential, completionHandler: ((Bool) -> Void)? = nil) { made.append(c) }
        override func completeAssertionRequest(using c: ASPasskeyAssertionCredential, completionHandler: ((Bool) -> Void)? = nil) { signed.append(c) }
        override func completeRequest(withSelectedCredential c: ASPasswordCredential, completionHandler: ((Bool) -> Void)? = nil) { passwords.append(c) }
    }
    private final class Controller: ProviderViewController {
        let context = Context()
        var client: FillClient?
        override var extensionContext: ASCredentialProviderExtensionContext { context }
        override func connect() -> FillClient { client! }
    }
    private let asked = Data(repeating: 9, count: 32)

    private func controller() -> Controller {
        let c = Controller()
        c.client = FillClient(rig.transport(as: .autofill))
        return c
    }
    private func settled(_ c: Controller, line: UInt = #line) async { await eventually(line: line) { ![.looking, .asking].contains(c.model.step) } }
    private func identity(_ credential: Data = Data(), _ user: String = "me") -> ASPasskeyCredentialIdentity {
        .init(relyingPartyIdentifier: "example.com", userName: user, credentialID: credential, userHandle: Data("one".utf8), recordIdentifier: nil)
    }
    private func registration(_ algorithms: [ASCOSEAlgorithmIdentifier] = [.ES256], user: String = "me", excluded: [Data] = []) -> ASPasskeyCredentialRequest {
        Registration(
            credentialIdentity: identity(Data(), user), clientDataHash: asked, userVerificationPreference: .discouraged, supportedAlgorithms: algorithms, extensionInput: nil as ASPasskeyRegistrationCredentialExtensionInput?).excluding(excluded)
    }
    /// Only macOS can fill in this list.
    private final class Registration: ASPasskeyCredentialRequest {
        private var excluded: [ASAuthorizationPlatformPublicKeyCredentialDescriptor] = []
        override var excludedCredentials: [ASAuthorizationPlatformPublicKeyCredentialDescriptor]? { excluded }
        func excluding(_ ids: [Data]) -> Self {
            excluded = ids.map { .init(credentialID: $0) }
            return self
        }
    }
    private func register(_ user: String) async throws -> Site256 {
        let c = controller()
        c.prepareInterface(forPasskeyRegistration: registration(user: user))
        c.model.fill()
        await eventually { c.context.made.count == 1 }
        return try Site256("example.com", credential: c.context.made[0].credentialID, attestation: c.context.made[0].attestationObject)
    }
    /// The only one on offer, and what it signs is accepted by `site` alone.
    private func signs(_ c: Controller, for site: Site256, _ user: String, line: UInt = #line) async {
        await settled(c, line: line)
        guard case .choices(let all) = c.model.step else { return XCTFail("\(c.model.step)", line: line) }
        XCTAssertEqual(all.map(\.username), [user], line: line)
        c.model.fill(all[0])
        await eventually(line: line) { c.context.signed.count == 1 }
        guard let s = c.context.signed.first else { return }
        XCTAssertEqual(s.credentialID, site.credential, line: line)
        XCTAssertTrue(site.accepts(.init(userHandle: s.userHandle, credential: s.credentialID, authenticatorData: s.authenticatorData, signature: s.signature), hash: asked), line: line)
    }

    func testOnlyThePasskeysThatTheRequestNamesAreOffered() async throws {
        _ = try await opened()
        let sites = [(try await register("me"), "me"), (try await register("you"), "you")]
        for (site, user) in sites {
            var c = controller()
            c.prepareInterfaceToProvideCredential(for: ASPasskeyCredentialRequest(
                credentialIdentity: identity(site.credential, user), clientDataHash: asked, userVerificationPreference: .required, supportedAlgorithms: [], extensionInput: nil as ASPasskeyAssertionCredentialExtensionInput?))
            await signs(c, for: site, user)
            c = controller()
            try signIn(c, allowed: [Data(count: 32), site.credential])
            await signs(c, for: site, user)
        }
        let c = controller()
        try signIn(c)
        await settled(c)
        guard case .choices(let all) = c.model.step else { return XCTFail("\(c.model.step)") }
        XCTAssertEqual(Set(all.map(\.username)), ["me", "you"], "a site that names none leaves the choice to the owner")
    }

    func testARegistrationAndASignInAsMacOSAsksForThem() async throws {
        _ = try await opened()
        var c = controller()
        c.prepareInterface(forPasskeyRegistration: registration())
        XCTAssertEqual(c.model.step, .offer(site: "example.com", user: "me"))
        XCTAssertEqual(rig.touch.texts, [], "nothing is made before the button")
        c.model.fill()
        c.model.fill() // a second click
        await eventually { c.context.made.count == 1 }
        XCTAssertEqual(rig.touch.texts.count, 1)
        let made = c.context.made[0]
        XCTAssertEqual(made.relyingParty, "example.com")
        XCTAssertEqual(made.clientDataHash, asked)
        let site = try Site256("example.com", credential: made.credentialID, attestation: made.attestationObject)

        c = controller()
        c.prepareInterfaceToProvideCredential(for: ASPasskeyCredentialRequest(
            credentialIdentity: identity(site.credential), clientDataHash: asked, userVerificationPreference: .required, supportedAlgorithms: [], extensionInput: nil as ASPasskeyAssertionCredentialExtensionInput?))
        await settled(c)
        guard case .choices(let all) = c.model.step else { return XCTFail("\(c.model.step)") }
        c.model.fill(all[0])
        await eventually { c.context.signed.count == 1 }
        let s = c.context.signed[0]
        XCTAssertEqual([s.relyingParty], ["example.com"])
        XCTAssertEqual(s.clientDataHash, asked)
        XCTAssertTrue(site.accepts(.init(userHandle: s.userHandle, credential: s.credentialID, authenticatorData: s.authenticatorData, signature: s.signature), hash: asked))
        XCTAssertEqual(c.context.ends, [])
    }

    func testTheSilentWaysAlwaysNeedTheOwner() async throws {
        let c = Controller()
        c.provideCredentialWithoutUserInteraction(for: registration())
        c.performWithoutUserInteractionIfPossible(passkeyRegistration: registration())
        XCTAssertEqual(c.context.ends, [.userInteractionRequired, .userInteractionRequired])
        XCTAssertNil(c.client, "it did not even connect")
    }

    /// What macOS hands over with a login page cannot be made by hand, only filled in.
    private final class Parameters: ASPasskeyCredentialRequestParameters, @unchecked Sendable {
        override var relyingPartyIdentifier: String { "example.com" }
        override var clientDataHash: Data { Data(repeating: 9, count: 32) }
        /// Such an object has no room for a value of its own.
        nonisolated(unsafe) static var allowed: [Data] = []
        override var allowedCredentials: [Data] { Self.allowed }
    }
    private func signIn(_ c: Controller, _ page: String = "https://login.example.com/", allowed: [Data] = []) throws {
        Parameters.allowed = allowed
        let p = try XCTUnwrap(class_createInstance(Parameters.self, 0) as? Parameters)
        c.prepareCredentialList(for: [ID(identifier: page, type: .URL)], requestParameters: p)
    }

    func testAPageThatTakesPasskeysStillGetsPasswords() async throws {
        let m = try await opened()
        try await m.add(.login, login("Login", site: "https://login.example.com"), request: UUID())
        var c = controller()
        try signIn(c)
        await settled(c)
        guard case .choices(let one) = c.model.step else { return XCTFail("\(c.model.step)") }
        XCTAssertEqual(one.map(\.title), ["Login"])
        c.model.fill(one[0])
        await eventually { c.context.passwords.count == 1 }
        XCTAssertEqual(c.context.passwords[0].password, "dummy-secret")

        c = controller()
        c.prepareInterface(forPasskeyRegistration: registration())
        c.model.fill()
        await eventually { c.context.made.count == 1 }
        c = controller()
        try signIn(c)
        await settled(c)
        guard case .choices(let two) = c.model.step else { return XCTFail("\(c.model.step)") }
        XCTAssertEqual(two.map { $0.passkey != nil }, [true, false])
        c.model.fill(two[0])
        await eventually { c.context.signed.count == 1 }
        // Where no password may go, the passkey still does: the browser has checked the site.
        c = controller()
        try signIn(c, "http://login.example.com")
        await settled(c)
        guard case .choices(let three) = c.model.step else { return XCTFail("\(c.model.step)") }
        XCTAssertEqual(three.count, 1)
    }

    func testALockedVaultWithoutAPasskeyShowsThePasswordsOnceOpen() async throws {
        let m = try await opened()
        try await m.add(.login, login("Login", site: "https://login.example.com"), request: UUID())
        m.lock()
        await m.refreshTouchID()
        var c = controller()
        try signIn(c)
        await settled(c)
        XCTAssertEqual(c.model.step, .locked)
        c.model.fill()
        await settled(c)
        guard case .choices(let one) = c.model.step else { return XCTFail("\(c.model.step)") }
        XCTAssertEqual(one.map(\.title), ["Login"])
        XCTAssertEqual(rig.touch.texts.count, 1)
        c = controller() // each sheet has a connection of its own
        try signIn(c, "https://nowhere.test")
        await settled(c)
        XCTAssertEqual(c.model.step, .stopped(.nothing(nil)))
    }

    func testMacOSHearsOfAnExcludedPasskeyOnlyAfterAYes() async throws {
        _ = try await opened()
        var c = controller()
        c.prepareInterface(forPasskeyRegistration: registration())
        c.model.fill()
        await eventually { c.context.made.count == 1 }
        let again = registration(excluded: [Data(count: 32), c.context.made[0].credentialID])
        c = controller()
        rig.touch.owner = .no
        c.prepareInterface(forPasskeyRegistration: again)
        c.model.fill()
        await settled(c)
        XCTAssertEqual(c.model.step, .stopped(.refused))
        XCTAssertEqual(c.context.ends, [])
        rig.touch.owner = .yes
        c.model.look()
        c.model.fill()
        await eventually { c.context.ends.count == 1 }
        XCTAssertEqual(c.context.ends, [.matchedExcludedCredential])
        XCTAssertEqual(c.context.made.count, 0)
    }

    /// In WebAuthn an empty list stands for the usual kinds.
    func testASiteThatNamesNoKindGetsTheUsualOne() async throws {
        _ = try await opened()
        let c = controller()
        c.prepareInterface(forPasskeyRegistration: registration([]))
        c.model.fill()
        await eventually { c.context.made.count == 1 }
    }

    func testAKindOfPasskeyWeDoNotMakeIsSaid() async throws {
        _ = try await opened()
        let c = controller()
        c.prepareInterface(forPasskeyRegistration: registration([ASCOSEAlgorithmIdentifier(rawValue: -8)]))
        c.model.fill()
        await settled(c)
        XCTAssertEqual(c.model.step, .stopped(.failure(.passkeyNotPossible)))
        XCTAssertFalse(Stop.failure(.passkeyNotPossible).canRetry)
        XCTAssertEqual(rig.touch.texts, [])
    }
}
