import AuthenticationServices
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// The extension's sheet without its looks, against the real agent.
@MainActor final class AutoFillTests: RigCase {
    private let page = FillClient.Page.address("https://example.test/login")
    private var filled: [FillModel.Filled] = []
    private var model: FillModel!

    private func start(_ page: FillClient.Page?, _ wanted: Wanted = .password) async {
        model = FillModel { [rig] in FillClient(rig!.transport(as: .autofill)) }
        begin(wanted, page)
        await settled()
    }
    private func begin(_ wanted: Wanted, _ page: FillClient.Page?) { model.start(.fill(wanted, page)) { self.filled.append($0) } }
    /// Neither looking nor asking.
    private func settled(line: UInt = #line) async { await eventually(line: line) { ![.looking, .asking].contains(model.step) } }
    private func finished(_ n: Int = 1, line: UInt = #line) async { await eventually(line: line) { filled.count == n } }
    private var choices: [FillClient.Choice] { if case .choices(let c) = model.step { c } else { [] } }
    private var first: FillClient.Choice { get throws { try XCTUnwrap(choices.first) } }

    private func add(_ m: AppModel, _ title: String, user: String = "me", site: String = "https://example.test") async throws {
        var p = login(title, secret: "secret of \(title)", site: site)
        (p.username, p.oneTimeCode) = (user, "JBSWY3DPEHPK3PXP")
        try await m.add(.login, p, request: UUID())
    }
    private func ready() async throws -> AppModel {
        let m = try await opened()
        try await add(m, "Example")
        try await add(m, "Elsewhere", site: "https://other.test")
        return m
    }
    private func lock(_ m: AppModel) async {
        m.lock()
        await m.refreshTouchID()
    }

    func testAChosenItemIsFilledAfterTheAgentAsked() async throws {
        let m = try await ready()
        try await add(m, "Second", user: "you")
        await start(page)
        XCTAssertEqual(Set(choices.map(\.title)), ["Example", "Second"])
        XCTAssertEqual(rig.touch.texts, [], "looking asks nothing")
        let second = try XCTUnwrap(choices.first { $0.title == "Second" })
        model.fill(second)
        XCTAssertEqual(model.step, .asking)
        model.fill(second) // a second click
        await finished()
        XCTAssertEqual(filled, [.password(user: "you", password: "secret of Second")])
        XCTAssertEqual(rig.touch.texts.count, 1)
        XCTAssertEqual(model.step, .looking, "no name is kept")
    }

    func testACodeIsFilled() async throws {
        _ = try await ready()
        await start(page, .code)
        XCTAssertEqual(model.wanted, .code)
        model.fill(try first)
        await finished()
        guard case .code(let code) = filled[0] else { return XCTFail("not a code") }
        XCTAssertEqual(code.count, 6)
        XCTAssertTrue(rig.touch.texts[0].contains("ワンタイムコード"))
    }

    func testOnlyWhatIsShownCanBeAskedFor() async throws {
        _ = try await ready()
        await start(page)
        model.fill()
        model.fill(.init(item: Data(count: 16), title: "Example", username: "me"))
        XCTAssertEqual(choices.map(\.title), ["Example"])
        XCTAssertEqual(rig.engine.count(.fill), 0)
        XCTAssertEqual(rig.touch.texts, [])
    }

    func testALockedVaultIsOpenedAndFilledWithOneButton() async throws {
        let m = try await ready()
        await lock(m)
        await start(page)
        XCTAssertEqual(model.step, .locked)
        model.fill()
        await finished()
        XCTAssertEqual(filled, [.password(user: "me", password: "secret of Example")])
        XCTAssertEqual(rig.touch.texts.count, 1)
    }

    func testALockedVaultWithSeveralItemsShowsThemOnceOpen() async throws {
        let m = try await ready()
        try await add(m, "Second")
        await lock(m)
        await start(page)
        model.fill()
        await settled()
        XCTAssertEqual(choices.count, 2)
        XCTAssertEqual(model.note, Failure.chooseOne.message)
        XCTAssertEqual(filled, [])
        model.fill(try first)
        XCTAssertNil(model.note)
        await finished()
        XCTAssertEqual(rig.touch.texts.count, 2, "opening was not a yes to an item")
    }

    func testNothingFits() async throws {
        let m = try await ready()
        for (wanted, name) in [(Wanted.password, "パスワード"), (.code, "ワンタイムコード")] {
            await start(.address("https://nowhere.test"), wanted)
            XCTAssertEqual(model.step, .stopped(.nothing(wanted)))
            XCTAssertTrue(Stop.nothing(wanted).message.contains("このページに合う\(name)は"))
        }
        await lock(m)
        await start(.address("https://nowhere.test"))
        XCTAssertEqual(model.step, .locked, "not known yet")
        model.fill()
        await settled()
        XCTAssertEqual(model.step, .stopped(.nothing(.password)))
        await start(.address("http://example.test"))
        XCTAssertEqual(model.step, .stopped(.failure(.badPage)))
    }

    func testANoFillsNothingAndCanBeTriedAgain() async throws {
        _ = try await ready()
        rig.touch.owner = .no
        await start(page)
        model.fill(try first)
        await settled()
        XCTAssertEqual(model.step, .stopped(.refused))
        XCTAssertTrue(Stop.refused.canRetry)
        rig.touch.owner = .yes
        model.look()
        await settled()
        model.fill(try first)
        await finished()
        XCTAssertEqual(filled.count, 1)
    }

    func testAnAgentThatIsNotThereIsToldFromALostOne() async throws {
        _ = try await ready()
        model = FillModel { FillClient(XPCTransport(build: Rig.build) {
            // Nobody has registered this name.
            NSXPCConnection(machServiceName: "com.quantum-box.gluon-dev.tests.\(UUID().uuidString)")
        }) }
        begin(.password, page)
        await settled()
        XCTAssertEqual(model.step, .stopped(.noAgent))
        XCTAssertTrue(Stop.noAgent.message.contains("Gluonを開いて"))

        await start(page)
        let rig = rig!
        rig.touch.owner = .silent
        rig.touch.meanwhile = { rig.dropConnections() }
        model.fill(try first)
        await settled()
        XCTAssertEqual(model.step, .stopped(.lost))
        rig.touch.meanwhile = nil
        rig.touch.owner = .yes
        model.look()
        await settled()
        XCTAssertEqual(choices.count, 1, "a new connection is made")
        XCTAssertEqual(filled, [])
    }

    func testClosingTheSheetEndsTheQuestionAndDropsALateAnswer() async throws {
        _ = try await ready()
        rig.touch.owner = .silent
        await start(page)
        model.fill(try first)
        await eventually { rig.touch.texts.count == 1 }
        model.leave()
        XCTAssertEqual(model.step, .looking)
        await eventually { rig.touch.cancelled == 1 }

        // The secret is already on its way when the sheet closes.
        rig.touch.owner = .yes
        let model = model!
        let left = expectation(description: "left")
        begin(.password, page)
        await settled()
        rig.engine.after.withLock {
            $0 = { op in
                guard op == .fill else { return }
                DispatchQueue.main.sync { MainActor.assumeIsolated { model.leave() } }
                left.fulfill()
            }
        }
        model.fill(try first)
        await fulfillment(of: [left], timeout: 10)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(filled, [])
        XCTAssertEqual(model.step, .looking)
    }

    /// The answer about the page before must not appear under the new one.
    func testANewRequestForgetsTheOneBefore() async throws {
        _ = try await ready()
        let hold = Hold(rig, .match)
        model = FillModel { [rig] in FillClient(rig!.transport(as: .autofill)) }
        begin(.password, page)
        await fulfillment(of: [hold.reached], timeout: 10)
        begin(.code, .address("https://nowhere.test"))
        hold.release()
        await settled()
        XCTAssertEqual(model.step, .stopped(.nothing(.code)))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.step, .stopped(.nothing(.code)))
    }

    func testAnItemChangedDuringTheQuestionIsShownAfresh() async throws {
        let m = try await ready()
        await start(page)
        let item = try XCTUnwrap(m.items.first { $0.title == "Example" })
        let rig = rig!
        let client = VaultClient(rig.transport())
        let look = try await background { try client.look(again: false) }
        let session = try XCTUnwrap(look.open).number
        rig.touch.meanwhile = {
            rig.touch.meanwhile = nil
            // Straight at the vault: over the agent it would be a second question.
            var p = Patch()
            p.title = "Renamed"
            let edit = Message.of(.number(session), .bytes(Data(count: 16)), .bytes(item.id), .bytes(item.revision), p.value)
            _ = try RustVault().call(rig.engine.handle.withLock { $0 }, .edit, edit)
        }
        model.fill(try first)
        await settled()
        XCTAssertEqual(choices.map(\.title), ["Renamed"])
        XCTAssertEqual(model.note, "項目が変わりました。もう一度選んでください")
        XCTAssertEqual(filled, [])
    }

    func testALockDuringTheQuestionLeadsBackToOpening() async throws {
        _ = try await ready()
        await start(page)
        let rig = rig!
        rig.touch.meanwhile = { rig.agent.lock() }
        model.fill(try first)
        await settled()
        XCTAssertEqual(model.step, .locked)
        XCTAssertEqual(model.note, Failure.sessionExpired.message)
        XCTAssertEqual(filled, [])
    }

    func testAVaultThatTouchIDCannotOpenSendsToGluon() async throws {
        let m = try await ready()
        rig.touch.fingers = nil
        m.lock()
        rig.engine.end()
        rig = Rig(root)
        await start(page)
        XCTAssertEqual(model.step, .stopped(.failure(.openGluon)))
    }

    func testWhatCannotGetBetterIsNotTriedAgain() {
        for f in [Failure.impostor, .unsigned, .badPage, .badRequest, .notAllowed] {
            XCTAssertFalse(Stop(f, .password, met: true).canRetry, "\(f)")
        }
        for f in [Failure.outdated, .openGluon, .promptOpen, .tooManyCancels, .unreachable, .notFound, .notConfirmed] {
            XCTAssertTrue(Stop(f, .password, met: true).canRetry, "\(f)")
        }
        XCTAssertFalse(Stop.noPage.canRetry)
        XCTAssertFalse(Stop.failure(.outdated).message.contains("登録"), "the extension cannot register anything")
    }

    // MARK: What macOS calls

    private typealias ID = ASCredentialServiceIdentifier

    func testThePageIsTheFirstOneAndPassedOnUnchanged() async throws {
        guard case .address(let a) = FillClient.Page([ID(identifier: "https://M.example.test/a?b", type: .URL), ID(identifier: "example.test", type: .domain)])
        else { return XCTFail("not an address") }
        XCTAssertEqual(a, "https://M.example.test/a?b")
        guard case .host(let h) = FillClient.Page([ID(identifier: "example.test", type: .domain)]) else { return XCTFail("not a host") }
        XCTAssertEqual(h, "example.test")
        XCTAssertNil(FillClient.Page([]))
        _ = newRig()
        await start(nil)
        XCTAssertEqual(model.step, .stopped(.noPage))
        XCTAssertEqual(rig.engine.ops.withLock { $0 }, [])
    }

    private final class Context: ASCredentialProviderExtensionContext {
        var ends: [ASExtensionError.Code] = []
        override func cancelRequest(withError error: any Error) { ends.append((error as? ASExtensionError)?.code ?? .failed) }
    }
    private final class Controller: ProviderViewController {
        let context = Context()
        var client: FillClient?
        override var extensionContext: ASCredentialProviderExtensionContext { context }
        override func connect() -> FillClient { client! }
    }

    func testMacOSClosingTheSheetEndsTheQuestion() async throws {
        _ = try await ready()
        rig.touch.owner = .silent
        let c = Controller()
        c.client = FillClient(rig.transport(as: .autofill))
        c.prepareCredentialList(for: [ID(identifier: "https://example.test/login", type: .URL)])
        model = c.model
        await settled()
        model.fill(try first)
        await eventually { rig.touch.texts.count == 1 }
        XCTAssertEqual(rig.touch.cancelled, 0)
        c.viewWillDisappear()
        await eventually { rig.touch.cancelled == 1 }
        XCTAssertEqual(model.step, .looking)
        XCTAssertEqual(c.context.ends, [], "macOS closed it, so it needs no answer")
    }

    func testTheSilentWayAlwaysNeedsTheOwner() {
        let page = ID(identifier: "https://example.test", type: .URL)
        let all: [any ASCredentialRequest] = [
            ASPasswordCredentialRequest(credentialIdentity: ASPasswordCredentialIdentity(serviceIdentifier: page, user: "me", recordIdentifier: nil)),
            ASOneTimeCodeCredentialRequest(credentialIdentity: ASOneTimeCodeCredentialIdentity(serviceIdentifier: page, label: "me", recordIdentifier: nil)),
        ]
        for request in all {
            let c = Controller()
            c.provideCredentialWithoutUserInteraction(for: request)
            XCTAssertEqual(c.context.ends, [.userInteractionRequired])
        }
    }
}
