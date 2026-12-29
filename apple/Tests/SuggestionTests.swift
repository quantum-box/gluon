import AuthenticationServices
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

struct NoSuggestions: SuggestionStore {
    func isEnabled() async -> Bool { false }
    func replace(with all: [Suggestion]) async throws {}
    func removeAll() async throws {}
}

/// Stands in for the one of macOS, which no test may touch.
private final class FakeStore: SuggestionStore, Sendable {
    struct Kept { var enabled = true, busy = 0, all = [Suggestion](), calls = 0 }
    let kept = Mutex(Kept())
    var all: [Suggestion] { kept.withLock { $0.all } }
    var calls: Int { kept.withLock { $0.calls } }
    func isEnabled() async -> Bool { kept.withLock { $0.enabled } }
    func replace(with all: [Suggestion]) async throws { try change(all) }
    func removeAll() async throws { try change([]) }
    private func change(_ new: [Suggestion]) throws {
        try kept.withLock {
            $0.calls += 1
            if $0.busy > 0 {
                $0.busy -= 1
                throw ASCredentialIdentityStoreError(.storeBusy)
            }
            $0.all = new
        }
    }
    /// As macOS does when the owner turns Gluon off or on in its settings. Whether it then empties the store is not known.
    func turn(_ on: Bool, emptied: Bool = true) { kept.withLock { ($0.enabled, $0.all) = (on, emptied ? [] : $0.all) } }
}

@MainActor final class SuggestionTests: RigCase {
    private let store = FakeStore()
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        try await super.setUp()
        suite = "gluon-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private func following(_ m: AppModel) -> Suggestions {
        let s = Suggestions(m, store, defaults: defaults, pause: { await Task.yield() })
        s.follow()
        return s
    }
    private func settled(_ s: Suggestions) async { while let r = s.running { await r.value } }
    private func add(_ m: AppModel, _ title: String, _ sites: [String], user: String = "me", code: String? = nil) async throws {
        var p = login(title, secret: "secret of \(title)")
        (p.username, p.sites, p.oneTimeCode) = (user, sites.map { Site(url: $0) }, code)
        try await m.add(.login, p, request: UUID())
    }
    private func makePasskey() async throws -> Data {
        let c = FillClient(rig.transport(as: .autofill))
        return try await background { try c.create(.init(site: "example.com", userName: "you", userHandle: Data("one".utf8), excluded: [], algorithms: [-7])) }.credential
    }
    private func item(_ m: AppModel, _ title: String) throws -> Item { try XCTUnwrap(m.items.first { $0.title == title }) }

    // MARK: What macOS may know

    func testOnlySitesAndUserNamesAreGiven() async throws {
        let m = try await opened()
        try await add(m, "Title one", ["https://a.example.test/login?x=1", "https://a.example.test/other", "https://b.example.test"], user: "m\u{202e}e", code: "JBSWY3DPEHPK3PXP")
        try await add(m, "Title two", [])
        try await m.add(.token, login("Title three", secret: "dummy-token-value-0000", site: "https://a.example.test"), request: UUID())
        let credential = try await makePasskey()
        await eventually { m.items.count == 4 }
        let all = try await m.suggestions(), one = try item(m, "Title one").id
        XCTAssertEqual(all.filter { $0.item == one }, [
            .init(.password, site: "https://a.example.test", user: "me", item: one), .init(.code, site: "https://a.example.test", user: "me", item: one),
            .init(.password, site: "https://b.example.test", user: "me", item: one), .init(.code, site: "https://b.example.test", user: "me", item: one),
        ])
        let key = try XCTUnwrap(all.first { $0.item != one })
        XCTAssertEqual(key, .init(.passkey(credential: credential, userHandle: Data("one".utf8)), site: "example.com", user: "you", item: key.item))
        XCTAssertEqual(all.count, 5, "nothing of an item without a site, or of a token")
        XCTAssertFalse("\(all)".contains("Title"))
        XCTAssertFalse("\(all)".contains("secret of"))
    }

    func testNobodyButTheWindowIsTold() async throws {
        let m = try await opened()
        try await add(m, "Example", ["https://example.test"])
        let look = try await background { [t = rig.transport()] in try VaultClient(t).look(again: false) }
        let s = Value.number(try XCTUnwrap(look.open).number)
        func ask(_ p: Program, _ values: [Value]) async throws {
            var bytes = [UInt8]()
            Value.list(values).write(to: &bytes)
            let t = rig.transport(as: p)
            _ = try await background { [bytes] in try t.send(AgentOp.suggestions.rawValue, bytes, nil) }
        }
        try await ask(.app, [s])
        for p in [Program.autofill, .chromeHost, .cli] { await assertThrows(.notAllowed) { try await ask(p, [s]) } }
        await assertThrows(.sessionExpired) { try await ask(.app, [.number(0)]) }
        XCTAssertEqual(rig.touch.texts, [])
    }

    func testWhatMacOSGetsNamesTheItemAndNothingElse() throws {
        let id = Data((0..<16).map { $0 * 17 })
        let text = "00112233445566778899aabbccddeeff"
        XCTAssertEqual(Record(id).text, text)
        XCTAssertEqual(Record(text: text)?.item, id)
        for bad in ["", "00", text + "00", text.uppercased(), "+0112233445566778899aabbccddeeff", "zz112233445566778899aabbccddeeff"] { XCTAssertNil(Record(text: bad), bad) }

        let p = try XCTUnwrap(MacSuggestions.identity(.init(.password, site: "https://example.test", user: "", item: id)) as? ASPasswordCredentialIdentity)
        XCTAssertEqual([p.serviceIdentifier.identifier, p.user, p.recordIdentifier], ["https://example.test", "ユーザー名なし", text])
        XCTAssertEqual(p.serviceIdentifier.type, .URL)
        let c = try XCTUnwrap(MacSuggestions.identity(.init(.code, site: "https://example.test", user: "me", item: id)) as? ASOneTimeCodeCredentialIdentity)
        XCTAssertEqual([c.serviceIdentifier.identifier, c.label, c.recordIdentifier], ["https://example.test", "me", text])
        let kind = Suggestion.Kind.passkey(credential: Data([1]), userHandle: Data([2]))
        let k = try XCTUnwrap(MacSuggestions.identity(.init(kind, site: "example.com", user: "me", item: id)) as? ASPasskeyCredentialIdentity)
        XCTAssertEqual([k.relyingPartyIdentifier, k.userName, k.recordIdentifier], ["example.com", "me", text])
        XCTAssertEqual([k.credentialID, k.userHandle], [Data([1]), Data([2])])
    }

    // MARK: Keeping up with the vault

    func testTheyFollowEveryChange() async throws {
        let m = try await opened(), s = following(m)
        XCTAssertTrue(s.on, "unless the owner turns it off")
        try await add(m, "Example", ["https://example.test"])
        await eventually { self.store.all.map(\.site) == ["https://example.test"] }
        var p = Patch()
        p.username = "you"
        try await m.edit(m.items[0], p)
        await eventually { self.store.all.map(\.user) == ["you"] }
        p = Patch()
        p.sites = [Site(url: "https://new.example.test")]
        try await m.edit(m.items[0], p)
        await eventually { self.store.all.map(\.site) == ["https://new.example.test"] }
        _ = try await makePasskey() // by another program
        await eventually { self.store.all.count == 2 }
        await m.locked()
        await settled(s)
        XCTAssertEqual(store.all.count, 2, "still offered while locked")
        try await m.unlock(.password(password))
        for i in m.items { try await m.delete(i) }
        await eventually { self.store.all.isEmpty }
    }

    func testAnotherVaultLeavesNothingOfTheOldOne() async throws {
        let m = try await opened(), s = following(m)
        try await add(m, "Example", ["https://example.test"])
        await eventually { self.store.all.count == 1 }
        await m.locked()
        try await m.create(password: other, startingOver: true)
        await eventually { self.store.all.isEmpty }
        await settled(s)
    }

    func testNoVaultMeansNoNames() async throws {
        store.kept.withLock { $0.all = [.init(.password, site: "https://old.test", user: "me", item: Data(count: 16))] }
        let m = AppModel(newRig().transport())
        await m.start()
        XCTAssertEqual(m.phase, .new)
        await settled(following(m))
        XCTAssertEqual(store.all, [])
    }

    func testTurningItOffTakesAllBackAtOnceAlsoWhileLocked() async throws {
        let m = try await opened(), s = following(m)
        try await add(m, "Example", ["https://example.test"])
        await eventually { self.store.all.count == 1 }
        await m.locked()
        s.set(false)
        await settled(s)
        XCTAssertEqual(store.all, [])
        try await m.unlock(.password(password))
        try await add(m, "More", ["https://more.example.test"])
        await settled(s)
        XCTAssertEqual(store.all, [])
        XCTAssertFalse(Suggestions(m, store, defaults: defaults).on, "also after the next start")
        s.set(true)
        await eventually { self.store.all.count == 2 }
    }

    func testTurnedOffInTheSettingsOfTheMac() async throws {
        let m = try await opened(), s = following(m)
        store.turn(false)
        try await add(m, "Example", ["https://example.test"])
        await settled(s)
        XCTAssertEqual(store.all, [])
        let calls = store.calls
        s.update()
        await settled(s)
        XCTAssertEqual(store.calls, calls, "it is not even tried")
        store.turn(true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await eventually { self.store.all.count == 1 }
    }

    /// macOS may have kept the names, and lets nobody remove them now.
    func testSwitchedOffWhileGluonIsOffInTheSettingsOfTheMac() async throws {
        let m = try await opened(), s = following(m)
        try await add(m, "Example", ["https://example.test"])
        await eventually { self.store.all.count == 1 }
        await settled(s)
        XCTAssertNil(s.note)
        store.turn(false, emptied: false)
        s.set(false)
        await settled(s)
        XCTAssertEqual(store.all.count, 1)
        XCTAssertTrue(try XCTUnwrap(s.note).contains("消せません"))
        store.turn(true, emptied: false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await eventually { self.store.all.isEmpty }
        await settled(s)
        XCTAssertNil(s.note)
    }

    func testSwitchedOnWhileLockedSaysThatItWaits() async throws {
        let m = try await opened(), s = following(m)
        try await add(m, "Example", ["https://example.test"])
        s.set(false)
        await settled(s)
        await m.locked()
        s.set(true)
        await settled(s)
        XCTAssertEqual(store.all, [])
        XCTAssertTrue(try XCTUnwrap(s.note).contains("次にロックを解除したとき"))
        try await m.unlock(.password(password))
        await eventually { self.store.all.count == 1 && s.note == nil }
    }

    func testABusyStoreIsTriedAgainAndAFailureIsSaid() async throws {
        let m = try await opened(), s = following(m)
        try await add(m, "Example", ["https://example.test"])
        await eventually { self.store.all.count == 1 }
        await settled(s)
        store.kept.withLock { $0.busy = 3 }
        s.set(false)
        await settled(s)
        XCTAssertEqual(store.all, [])
        XCTAssertNil(s.problem)
        s.set(true)
        await settled(s)
        store.kept.withLock { $0.busy = 100 }
        s.set(false)
        await settled(s)
        XCTAssertTrue(try XCTUnwrap(s.problem).contains("サイトとユーザー名を、まだ消せていません"))
        store.kept.withLock { $0.busy = 0 }
        s.update()
        await settled(s)
        XCTAssertEqual(store.all, [])
        XCTAssertNil(s.problem)
    }

    // MARK: Choosing one

    private final class Context: ASCredentialProviderExtensionContext {
        var ends: [ASExtensionError.Code] = []
        var passwords: [ASPasswordCredential] = [], codes: [ASOneTimeCodeCredential] = [], signed: [ASPasskeyAssertionCredential] = []
        override func cancelRequest(withError error: any Error) { ends.append((error as? ASExtensionError)?.code ?? .failed) }
        override func completeRequest(withSelectedCredential c: ASPasswordCredential, completionHandler: ((Bool) -> Void)? = nil) { passwords.append(c) }
        override func completeOneTimeCodeRequest(using c: ASOneTimeCodeCredential, completionHandler: ((Bool) -> Void)? = nil) { codes.append(c) }
        override func completeAssertionRequest(using c: ASPasskeyAssertionCredential, completionHandler: ((Bool) -> Void)? = nil) { signed.append(c) }
    }
    private final class Controller: ProviderViewController {
        let context = Context()
        var client: FillClient?
        override var extensionContext: ASCredentialProviderExtensionContext { context }
        override func connect() -> FillClient { client! }
    }
    /// What macOS does when the owner chooses this one under a field.
    private func choose(_ s: Suggestion) async -> Controller {
        let c = Controller(), id = MacSuggestions.identity(s)
        c.client = FillClient(rig.transport(as: .autofill))
        let request: any ASCredentialRequest = switch s.kind {
        case .password: ASPasswordCredentialRequest(credentialIdentity: id as! ASPasswordCredentialIdentity)
        case .code: ASOneTimeCodeCredentialRequest(credentialIdentity: id as! ASOneTimeCodeCredentialIdentity)
        case .passkey: ASPasskeyCredentialRequest(
            credentialIdentity: id as! ASPasskeyCredentialIdentity, clientDataHash: Data(count: 32), userVerificationPreference: .preferred,
            supportedAlgorithms: [], extensionInput: nil as ASPasskeyAssertionCredentialExtensionInput?)
        }
        c.provideCredentialWithoutUserInteraction(for: request)
        XCTAssertEqual(c.context.ends, [.userInteractionRequired], "never without the owner")
        c.prepareInterfaceToProvideCredential(for: request)
        await eventually { c.model.step != .asking }
        return c
    }

    func testAChosenOneStillGetsTheQuestionOfTheAgent() async throws {
        let m = try await opened()
        try await add(m, "Example", ["https://example.test"], code: "JBSWY3DPEHPK3PXP")
        try await add(m, "Second", ["https://example.test"], user: "you")
        _ = try await makePasskey()
        await eventually { m.items.count == 3 }
        let all = try await m.suggestions(), asked = rig.touch.texts.count
        let second = try item(m, "Second").id
        var c = await choose(try XCTUnwrap(all.first { $0.item == second }))
        XCTAssertEqual(c.context.passwords.map(\.password), ["secret of Second"], "exactly the chosen one")
        XCTAssertEqual(rig.touch.texts.last, "Safariなどの自動入力から、Macの候補で選んだexample.test用の「Second」（ユーザー名「you」）のユーザー名とパスワードを、今のページに入力（どのページかはMacが確かめ、Gluonには分かりません）")
        c = await choose(try XCTUnwrap(all.first { $0.kind == .code }))
        XCTAssertEqual(c.context.codes.map(\.code.count), [6])
        c = await choose(try XCTUnwrap(all.last))
        XCTAssertEqual(c.context.signed.map(\.userHandle), [Data("one".utf8)])
        XCTAssertEqual(rig.touch.texts.count, asked + 3)
        rig.touch.owner = .no
        for s in [all[0], try XCTUnwrap(all.last)] {
            c = await choose(s)
            XCTAssertEqual(c.model.step, .stopped(.refused))
            XCTAssertEqual(c.context.passwords.count + c.context.codes.count + c.context.signed.count, 0)
        }
    }

    func testOpeningTheVaultFillsNothingYet() async throws {
        let m = try await opened()
        try await add(m, "Example", ["https://example.test"])
        let one = try await m.suggestions()[0]
        await m.locked()
        await m.refreshTouchID()
        let before = rig.touch.texts.count
        let c = await choose(one)
        XCTAssertEqual(c.context.passwords.count, 1)
        let texts = Array(rig.touch.texts.dropFirst(before))
        XCTAssertEqual(texts.count, 2, "the page is not known, so one yes is not enough")
        XCTAssertEqual(texts[0], "Safariなどの自動入力から、Macの候補で選んだexample.test用のユーザー名とパスワードを入力するため、保管庫のロックを解除（この後、もう一度確認します）")
    }

    func testAnOldOneGivesNothing() async throws {
        let m = try await opened()
        try await add(m, "Example", ["https://example.test"])
        _ = try await makePasskey()
        await eventually { m.items.count == 2 }
        let old = try await m.suggestions()
        var p = Patch()
        p.sites = [Site(url: "https://moved.example.test")]
        try await m.edit(try item(m, "Example"), p)
        try await m.delete(try XCTUnwrap(m.items.first { !$0.passkeys.isEmpty }))
        let asked = rig.touch.texts.count
        for s in old {
            let c = await choose(s)
            XCTAssertEqual(c.model.step, .stopped(.stale))
            XCTAssertFalse(Stop.stale.canRetry)
        }
        XCTAssertEqual(rig.touch.texts.count, asked)
    }

    func testASuggestionAlwaysNamesItsItemAndNeverComesFromChrome() async throws {
        let m = try await opened()
        try await add(m, "Example", ["https://example.test"])
        let id = m.items[0].id, page = FillClient.Page.suggested("https://example.test")
        let (safari, chrome) = (FillClient(rig.transport(as: .autofill)), FillClient(rig.transport(as: .chromeHost)))
        await assertThrows(.badRequest) { _ = try await background { try safari.find(.password, page) } }
        await assertThrows(.badRequest) { _ = try await background { try safari.password(page) } }
        for item in [nil, id] { await assertThrows(.badRequest) { _ = try await background { try chrome.password(page, item: item) } } }
        XCTAssertEqual(rig.touch.texts, [])
    }
}
