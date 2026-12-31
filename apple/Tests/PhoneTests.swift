import CryptoKit
import XCTest
@testable import GluonAgentCore
@testable import GluonCore
@testable import GluonPhoneLink

private let relay = URL(string: "https://relay.example")!

private actor FakeCloud: Mailbox {
    struct Down: Error {}
    private(set) var letters: [Place: Data] = [:]
    private(set) var all: [Data] = []
    private var down = false
    func set(down: Bool) { self.down = down }
    func put(_ letter: Data, at place: Place) throws {
        if down { throw Down() }
        letters[place] = letter
        all.append(letter)
    }
    func take(at place: Place) throws -> Data? {
        if down { throw Down() }
        return letters[place]
    }
    func remove(at place: Place) throws { letters[place] = nil }
}

private struct SoftKey: PhoneKey {
    let key = P256.KeyAgreement.PrivateKey()
    var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
    func agree(with partners: [P256.KeyAgreement.PublicKey]) async throws -> [SharedSecret] { try partners.map { try key.sharedSecretFromKeyAgreement(with: $0) } }
}

@MainActor private final class Kept: PhoneKeeping {
    var record: PhoneRecord?
    func load() -> PhoneRecord? { record }
    func save(_ r: PhoneRecord) { record = r }
    func remove() { record = nil }
}

@MainActor final class PhoneTests: RigCase {
    private let cloud = FakeCloud()
    private let kept = Kept()
    private let key = SoftKey()
    private var pair: Pair!
    private var phone: Approver { Approver(pair, key, cloud) }
    private let reference = "op://Gluon/Example/password"

    private func read(_ reference: String? = nil) async throws -> String {
        let r = reference ?? self.reference
        return try await background { [c = CLIClient(rig.transport(as: .cli))] in try c.read(r) }
    }
    private func start() async throws -> AppModel {
        rig = Rig(root, phone: PhoneLine(relay, cloud, kept, every: .milliseconds(5)))
        let m = AppModel(rig.transport())
        m.readingTime = .zero
        await m.start()
        try await m.create(password: password)
        try await m.add(.login, login("Example"), request: UUID())
        return m
    }
    private func join(_ m: AppModel) async throws {
        let code = try await m.startPairing()
        pair = try XCTUnwrap(Pair(code: code))
        let done = Task { try await m.finishPairing() }
        try await phone.hello(from: "My\n「iPhone」")
        try await done.value
        for _ in 0..<500 { // it is sent beside the rest
            if await cloud.letters[pair.place(.welcome)] != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    /// With a phone, after the password, and locked again.
    private func locked() async throws -> AppModel {
        let m = try await start()
        try await join(m)
        m.lock()
        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        rig.agent.lock()
        await eventually { m.phase == .locked }
        return m
    }
    private func question(line: UInt = #line) async throws -> Asked {
        for _ in 0..<500 {
            if let a = try await phone.question() { return a }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the phone was not asked", line: line)
        throw CancellationError()
    }
    private func noQuestionIsLeft(line: UInt = #line) async throws {
        for _ in 0..<500 {
            // What tells the phone that it is connected stays until the phone has read it.
            if await cloud.letters.keys.allSatisfy({ $0 == pair?.place(.welcome) }) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("a letter stays behind", line: line)
    }

    func testAPhoneCountsOnlyAfterAYesOnTheMac() async throws {
        let m = try await start()
        await m.refreshPhone()
        XCTAssertEqual(m.phone, PhoneState(possible: true, name: nil, opens: false))
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await self.join(m) }
        XCTAssertNil(kept.record)
        rig.touch.owner = .yes
        try await join(m)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「My『iPhone』」を、vltコマンドの確認に答えられるスマホとして登録（Macがロック中でも、1件ずつ許可できます）")
        XCTAssertEqual(m.phone, PhoneState(possible: true, name: "My『iPhone』", opens: false))
        await assertThrows(.alreadyExists) { _ = try await m.startPairing() }
        try await m.removePhone()
        XCTAssertNil(kept.record)
        rig.agent.lock()
        await eventually { m.phase == .locked }
        await assertThrows(.sessionExpired, "nobody adds a phone to a locked vault") { _ = try await m.startPairing() }
        try await noQuestionIsLeft()
    }

    /// One picture for a phone that joins the vault and may then answer as well.
    func testAPhoneThatJoinedIsFoundWaiting() async throws {
        let m = try await start()
        var there = await m.phoneIsThere()
        XCTAssertFalse(there, "nobody started")
        let (sync, code) = (SyncCode.text(Data([1, 2, 3])), try await m.startPairing())
        let both = SyncCode.all(sync, phone: code, hint: Data([4, 5, 6]))
        XCTAssertEqual(SyncCode.read(both), Data([1, 2, 3]))
        XCTAssertEqual(SyncCode.read("\n\(sync) \n"), Data([1, 2, 3]))
        XCTAssertEqual(SyncCode.hint(both), Data([4, 5, 6]))
        XCTAssertEqual(SyncCode.all(sync, phone: nil, hint: nil), sync)
        XCTAssertNil(SyncCode.hint(SyncCode.all(sync, phone: code, hint: nil)))
        let without = SyncCode.all(sync, phone: nil, hint: Data([4, 5, 6]))
        XCTAssertEqual(SyncCode.hint(without), Data([4, 5, 6]))
        XCTAssertNil(Pair(beside: without))
        XCTAssertNil(SyncCode.read(code + " " + sync), "in this order only")
        XCTAssertNil(Pair(code: both), "it does more than the page for questions says")
        XCTAssertNil(Pair(beside: sync))
        pair = try XCTUnwrap(Pair(beside: both))
        XCTAssertEqual(pair, Pair(code: code))
        there = await m.phoneIsThere()
        XCTAssertFalse(there, "a Mac read it, or nobody yet")
        try await phone.hello(from: "iPhone")
        there = await m.phoneIsThere()
        XCTAssertTrue(there)
        XCTAssertNil(kept.record, "the owner has not said yes")
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.finishPairing() }
        XCTAssertNil(kept.record)
        var welcome = try await phone.welcomed()
        XCTAssertFalse(welcome)
        rig.touch.owner = .yes // once more, without the phone
        try await m.finishPairing()
        for _ in 0..<500 where !welcome {
            try await Task.sleep(for: .milliseconds(10))
            welcome = try await phone.welcomed()
        }
        XCTAssertTrue(welcome, "or the phone would not know that it is connected")
        welcome = try await phone.welcomed()
        XCTAssertFalse(welcome)
        XCTAssertEqual(m.phone?.name, "iPhone")
    }

    func testLockingEndsAPairing() async throws {
        let m = try await start()
        pair = Pair(code: try await m.startPairing())
        let done = Task { try await m.finishPairing() }
        try await Task.sleep(for: .milliseconds(50))
        rig.agent.lock()
        do { try await done.value; XCTFail("it went on") } catch {}
        XCTAssertNil(kept.record)
    }

    func testTheFirstAnswerCountsForBoth() async throws {
        let m = try await start()
        try await join(m)
        // Nobody is at the Mac.
        rig.touch.owner = .silent
        var given = Task { try await self.read() }
        var asked = try await question()
        XCTAssertEqual(asked.question.text, rig.touch.texts.last)
        XCTAssertNil(asked.question.half, "the vault is open")
        try await phone.allow(asked)
        var text = try await given.value
        XCTAssertEqual(text, "dummy-secret")
        try await noQuestionIsLeft()
        // A no on the phone ends it on the Mac as well.
        given = Task { try await self.read() }
        asked = try await question()
        let cancelled = rig.touch.cancelled
        try await phone.refuse(asked)
        await assertThrows(.notGiven) { _ = try await given.value }
        XCTAssertGreaterThan(rig.touch.cancelled, cancelled)
        try await noQuestionIsLeft()
        // The Mac is faster.
        rig.touch.owner = .yes
        text = try await read()
        XCTAssertEqual(text, "dummy-secret")
        try await noQuestionIsLeft()
        // The Mac cannot ask now, but the phone can.
        rig.touch.owner = .wrongFinger
        given = Task { try await self.read() }
        try await phone.allow(try await question())
        text = try await given.value
        XCTAssertEqual(text, "dummy-secret")
        // And the other way round.
        await cloud.set(down: true)
        rig.touch.owner = .yes
        text = try await read()
        XCTAssertEqual(text, "dummy-secret")
    }

    func testOnlyVltAsksThePhone() async throws {
        let m = try await start()
        try await join(m)
        let before = await cloud.all.count
        m.selection = m.items[0].id
        try await m.reveal(.secret)
        let after = await cloud.all.count
        XCTAssertEqual(before, after)
    }

    func testALockedVaultGivesOneAnswerAndStaysLocked() async throws {
        let m = try await locked()
        await m.refreshPhone()
        XCTAssertEqual(m.phone?.opens, true)
        let (texts, locks) = (rig.touch.texts.count, rig.engine.count(.lock))
        let given = Task { try await self.read() }
        let asked = try await question()
        XCTAssertTrue(asked.question.text.hasPrefix("vltコマンドから、ロック中の保管庫を一度だけ開き、項目「Example」の欄「password」を"), asked.question.text)
        XCTAssertEqual(rig.engine.count(.unlockDevice), 0, "nothing is opened before the yes")
        try await phone.allow(asked)
        let text = try await given.value
        XCTAssertEqual(text, "dummy-secret")
        XCTAssertFalse(rig.agent.isOpen)
        XCTAssertEqual(m.phase, .locked)
        XCTAssertEqual(rig.engine.count(.lock), locks + 1)
        XCTAssertEqual(rig.engine.done.withLock { $0.suffix(5) }, [.unlockDevice, .locate, .list, .reveal, .lock])
        XCTAssertEqual(rig.touch.texts.count, texts, "nobody is asked at the Mac")
        await assertThrows(.sessionExpired, "for the window as well") { _ = try await m.startPairing() }
        // The same answer once more is good for nothing.
        let again = Task { try await self.read() }
        let second = try await question()
        XCTAssertNotEqual(second.question.id, asked.question.id)
        try await phone.allow(asked)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rig.engine.count(.unlockDevice), 1)
        try await phone.refuse(second)
        await assertThrows(.notGiven) { _ = try await again.value }
        // The owner can still open it as before.
        try await m.unlock(.password(password))
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), [.notConfirmed, .read])
        XCTAssertEqual(m.activity.last?.about, "「Example」のパスワード")
    }

    func testALockedVaultWithoutItsHalfAsksNobody() async throws {
        let m = try await start()
        try await join(m)
        rig.agent.lock() // opened before there was a phone
        await eventually { m.phase == .locked }
        let before = await cloud.all.count
        await assertThrows(.notGiven) { _ = try await self.read() }
        try await m.unlock(.password(password))
        rig.agent.lock()
        await eventually { m.phase == .locked }
        for name in ["op://Gluon/Exa\u{200b}mple/password", "op://Gluon/「a」/password", "op://Gluon/\(String(repeating: "a", count: 61))/password", "Example", ""] {
            await assertThrows(.notGiven, name) { _ = try await self.read(name) }
        }
        rig.clock.advance(.seconds(15 * 24 * 60 * 60))
        await assertThrows(.notGiven, "too old") { _ = try await self.read() }
        let after = await cloud.all.count
        XCTAssertEqual(before, after)
    }

    func testNothingIsGivenIfSomethingHappensMeanwhile() async throws {
        let m = try await locked()
        for what in ["a lock", "too late", "the phone is taken away"] {
            let given = Task { try await self.read() }
            let asked = try await question()
            switch what {
            case "a lock": rig.agent.lock()
            case "too late": rig.clock.advance(.seconds(101))
            default: try await m.removePhone()
            }
            try await phone.allow(asked)
            await assertThrows(.notGiven, what) { _ = try await given.value }
        }
        XCTAssertEqual(rig.engine.count(.reveal), 0)
        XCTAssertFalse(rig.agent.isOpen)
    }

    func testAnUnknownItemLeavesTheVaultLocked() async throws {
        _ = try await locked()
        let given = Task { try await self.read("op://Gluon/Nothing/password") }
        try await phone.allow(try await question())
        await assertThrows(.notGiven) { _ = try await given.value }
        XCTAssertEqual(rig.engine.done.withLock { $0.last }, .lock)
        XCTAssertFalse(rig.agent.isOpen)
    }

    /// Whoever has seen the code and can write to the server still has no yes.
    func testAnotherKeyCannotSayYes() async throws {
        _ = try await locked()
        let given = Task { try await self.read() }
        let asked = try await question()
        try await Approver(pair, SoftKey(), cloud).allow(asked)
        await assertThrows(.notGiven) { _ = try await given.value }
        XCTAssertEqual(rig.engine.count(.unlockDevice), 0)
    }

    func testAYesIsForOneTextAlone() throws {
        let (mac, phone) = (P256.KeyAgreement.PrivateKey(), P256.KeyAgreement.PrivateKey())
        let yes = try Yes.make(try phone.sharedSecretFromKeyAgreement(with: mac.publicKey), question: Data("a".utf8), carrying: Data("more".utf8))
        let shared = try mac.sharedSecretFromKeyAgreement(with: phone.publicKey)
        XCTAssertEqual(try Yes.check(yes, shared, question: Data("a".utf8)), Data("more".utf8))
        XCTAssertThrowsError(try Yes.check(yes, shared, question: Data("b".utf8)))
    }

    func testLettersTellNothingAndCannotBeSwapped() throws {
        let p = Pair(relay: relay)
        let (short, long) = (try p.seal(Data("a".utf8), as: .question), try p.seal(Data(repeating: 0x61, count: 900), as: .question))
        XCTAssertEqual(short.count, long.count)
        XCTAssertThrowsError(try p.open(short, as: .answer))
        XCTAssertThrowsError(try Pair(relay: relay).open(short, as: .question))
        XCTAssertEqual(Set([Letter.hello, .question, .answer].map(p.place)).count, 3)
        XCTAssertEqual(Pair(code: p.code), p)
        for bad in ["", "https://example.test", "gluon-phone:1:", "gluon-phone:1:YQ==:https://relay.example", p.code.replacingOccurrences(of: "https", with: "http"), p.code + "/path", p.code + "?a"] { XCTAssertNil(Pair(code: bad)) }
    }

    func testABuildWithoutTheWaySaysSo() async throws {
        let m = try await opened()
        await m.refreshPhone()
        XCTAssertEqual(m.phone, PhoneState(possible: false, name: nil, opens: false))
        await assertThrows(.noPhone) { _ = try await m.startPairing() }
    }
}

/// The same numbers are checked by the app for Android, which makes the same letters again from them.
final class PhoneVectorTests: XCTestCase {
    private struct Vectors: Codable {
        let code, hello, question, answer: String
        let nonce, letter, mac, phone, yes, more: Data
        let text: String
    }
    private var file: URL { URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../phone-vectors.json") }

    func testBothPhonesSpeakAlike() throws {
        if ProcessInfo.processInfo.environment["GLUON_NEW_VECTORS"] != nil { try make() }
        let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        let pair = try XCTUnwrap(Pair(code: v.code))
        XCTAssertEqual([Letter.hello, .question, .answer].map { pair.place($0).name }, [v.hello, v.question, v.answer])
        let bytes = try pair.open(v.letter, as: .question)
        let q = try JSONDecoder().decode(Question.self, from: bytes)
        XCTAssertEqual(q.text, v.text)
        let (mac, phone) = (try P256.KeyAgreement.PrivateKey(rawRepresentation: v.mac), try P256.KeyAgreement.PrivateKey(rawRepresentation: v.phone))
        XCTAssertEqual(q.lock, mac.publicKey.x963Representation)
        XCTAssertEqual(try Yes.check(v.yes, try mac.sharedSecretFromKeyAgreement(with: phone.publicKey), question: bytes), v.more)
    }

    private func make() throws {
        let pair = Pair(relay: relay)
        let (mac, phone) = (P256.KeyAgreement.PrivateKey(), P256.KeyAgreement.PrivateKey())
        let text = "項目「Example/1」の\"password\"を出力"
        let q = Question(id: Data([1, 2, 3]), text: text, until: Date(timeIntervalSince1970: 1_800_000_000.5), lock: mac.publicKey.x963Representation, half: nil)
        let letter = try pair.seal(try JSONEncoder().encode(q), as: .question), more = Data("more".utf8)
        let yes = try Yes.make(try phone.sharedSecretFromKeyAgreement(with: mac.publicKey), question: try pair.open(letter, as: .question), carrying: more)
        let v = Vectors(
            code: pair.code, hello: pair.place(.hello).name, question: pair.place(.question).name, answer: pair.place(.answer).name,
            nonce: yes.prefix(12), letter: letter, mac: mac.rawRepresentation, phone: phone.rawRepresentation, yes: yes, more: more, text: text)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(v).write(to: file)
    }

    /// Only with `GLUON_RELAY`, the address of `node relay/start.mjs`.
    func testARealServerCarriesALetter() async throws {
        guard let s = ProcessInfo.processInfo.environment["GLUON_RELAY"], let u = URL(string: s) else { throw XCTSkip("no server") }
        let (box, place) = (RelayMailbox(u), Pair(relay: relay).place(.question))
        var got = try await box.take(at: place)
        XCTAssertNil(got)
        try await box.put(Data([1, 2]), at: place)
        got = try await box.take(at: place)
        XCTAssertEqual(got, Data([1, 2]))
        do { // this one has no key for it, and says so
            try await box.wake(token: String(repeating: "ab", count: 32), at: place)
            XCTFail("it cannot wake a phone")
        } catch {}
        try await box.remove(at: place)
        got = try await box.take(at: place)
        XCTAssertNil(got)
    }
}
