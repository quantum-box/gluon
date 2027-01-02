import CryptoKit
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// What the programs that fill in pages get, over the same connection as when shipped.
@MainActor final class FillTests: RigCase {
    private nonisolated static let page = FillClient.Page.address("https://example.test/login?next=1")

    private func fill(_ p: Program) -> FillClient { FillClient(rig.transport(as: p)) }
    private func filled(_ c: FillClient, _ page: FillClient.Page = page, _ item: Data? = nil) async throws -> [String] {
        let r = try await background { try c.password(page, item: item) }
        return [r.username, r.password]
    }
    private func find(_ c: FillClient, _ wanted: Wanted = .password, _ page: FillClient.Page = page) async throws -> (ready: Ready, choices: [FillClient.Choice]) {
        try await background { try c.find(wanted, page) }
    }
    private func add(_ m: AppModel, _ title: String, _ site: Site, user: String = "me", code: String? = nil) async throws {
        var p = login(title, secret: "secret of \(title)")
        (p.username, p.sites, p.oneTimeCode) = (user, [site], code)
        try await m.add(.login, p, request: UUID())
    }
    /// An open vault with one item for the page and one for elsewhere.
    private func ready(promptLimit: Duration = .seconds(30)) async throws -> AppModel {
        let m = try await opened(promptLimit: promptLimit)
        try await add(m, "Example", Site(url: "https://example.test"), code: "JBSWY3DPEHPK3PXP")
        try await add(m, "Elsewhere", Site(url: "https://other.test"))
        return m
    }
    private func item(_ m: AppModel, _ title: String) throws -> Item { try XCTUnwrap(m.items.first { $0.title == title }) }
    /// Nothing secret has left the vault.
    private func assertNothingFilled(_ why: String = "", line: UInt = #line) {
        XCTAssertEqual(rig.engine.done.withLock { $0.filter { [.fill, .reveal, .oneTimeCode].contains($0) } }, [], why, line: line)
    }
    private func locked(_ m: AppModel) async {
        m.lock()
        await m.refreshTouchID()
    }

    func testAYesFillsWhatTheQuestionNamed() async throws {
        _ = try await ready()
        for (p, name) in [(Program.chromeHost, "Chrome"), (.autofill, "Safariなどの自動入力")] {
            let c = fill(p)
            var got = try await filled(c)
            XCTAssertEqual(got, ["me", "secret of Example"])
            XCTAssertEqual(rig.touch.texts.last, "\(name)から、example.testのページに、「Example」（ユーザー名「me」）のユーザー名とパスワードを入力")
            let code = try await background { try c.code(Self.page) }
            XCTAssertEqual(code.code.count, 6)
            XCTAssertTrue(1...30 ~= code.secondsLeft)
            XCTAssertEqual(rig.touch.texts.last, "\(name)から、example.testのページに、「Example」（ユーザー名「me」）のワンタイムコードを入力")
            got = try await filled(c)
            XCTAssertEqual(got.count, 2)
        }
        XCTAssertEqual(rig.touch.texts.count, 6, "each one asks")
        XCTAssertNil(rig.clipboard.text)
    }

    func testAVaultThatIsTurnedOffIsFilledInNowhere() async throws {
        let m = try await ready(), c = fill(.chromeHost)
        let id = try await m.name(nil, "Work"), work = try XCTUnwrap(m.spaces.first { $0.id == id })
        try await m.arrange(try item(m, "Example"), { var s = try item(m, "Example").shelf; s.space = id; return s }())
        var got = try await find(c)
        XCTAssertEqual(got.ready, .yes)
        await m.setQuiet(work, true)
        got = try await find(c)
        XCTAssertEqual(got.ready, .nothing)
        await assertThrows(.notFound) { _ = try await filled(c) }
        assertNothingFilled()
        await m.setQuiet(work, false)
        let now = try await filled(c)
        XCTAssertEqual(now, ["me", "secret of Example"])
    }

    /// Made after the yes, however long the question was open.
    func testACodeIsFreshWhenItIsHandedOver() async throws {
        let now = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let m = AppModel(newRig(time: { now.withLock { $0 } }).transport())
        await m.start()
        try await m.create(password: password)
        try await add(m, "Example", Site(url: "https://example.test"), code: "JBSWY3DPEHPK3PXP")
        rig.touch.meanwhile = { now.withLock { $0 += 25 } }
        let c = fill(.chromeHost)
        let code = try await background { try c.code(Self.page) }
        XCTAssertEqual(code.secondsLeft, 5)
    }

    func testBeforeAYesChromeLearnsOnlyThatThereIsSomething() async throws {
        let m = try await ready()
        let (chrome, safari) = (fill(.chromeHost), fill(.autofill))
        var r = try await find(chrome)
        XCTAssertEqual(r.ready, .yes)
        XCTAssertEqual(r.choices, [])
        r = try await find(safari)
        XCTAssertEqual(r.choices, [.init(item: try item(m, "Example").id, title: "Example", username: "me")], "and nothing about other sites")
        for c in [chrome, safari] {
            r = try await find(c, .password, .address("https://nowhere.test"))
            XCTAssertEqual(r.ready, .nothing)
            r = try await find(c, .code, .address("https://other.test"))
            XCTAssertEqual(r.ready, .nothing)
            await assertThrows(.badPage) { _ = try await self.find(c, .password, .address("http://example.test")) }
        }
        await locked(m)
        for c in [chrome, safari] {
            for page in ["https://example.test", "https://nowhere.test"] {
                r = try await find(c, .password, .address(page))
                XCTAssertEqual(r.ready, .locked, "a locked vault does not say what it holds")
                XCTAssertEqual(r.choices, [])
            }
        }
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()
    }

    private func addCard(_ m: AppModel, _ title: String = "Visa") async throws {
        var d = Draft()
        (d.kind, d.title, d.username, d.secret) = (.card, title, "HANAKO SAMPLE", "4111 1111 1111 1111")
        d.fields[0].value = "12/30"
        d.fields[1].value = "123"
        try await m.add(.card, d.patch, request: UUID())
    }

    func testACardAndAnAddressAreFilledInOnAnyPageAfterAYesThatNamesIt() async throws {
        let m = try await ready()
        try await addCard(m)
        var d = Draft()
        (d.kind, d.title, d.username) = (.address, "Home", "見本 花子")
        for (name, value) in ["postal-code": "100-0001", "tel": "03-1234-5678"] { d.fields[try XCTUnwrap(d.fields.firstIndex { $0.name == name })].value = value }
        try await m.add(.address, d.patch, request: UUID())
        let c = fill(.chromeHost)
        for page in ["https://shop.test", "https://example.test:444"] {
            let card = try await background { try c.parts(.card, .address(page)) }
            XCTAssertEqual(card, ["cc-number": "4111111111111111", "cc-name": "HANAKO SAMPLE", "cc-exp-month": "12", "cc-exp-year": "2030", "cc-csc": "123"])
            XCTAssertEqual(rig.touch.texts.last, "Chromeから、\(page.dropFirst(8))のページに、「Visa」のカードの番号、有効期限、セキュリティコード、名前を入力")
        }
        let home = try await background { try c.parts(.address, .address("https://shop.test")) }
        XCTAssertEqual(home["name"], "見本 花子")
        XCTAssertEqual(home["postal-code"], "100-0001")
        XCTAssertEqual(rig.touch.texts.last, "Chromeから、shop.testのページに、「Home」の氏名、住所、電話番号、メールアドレスを入力")
        XCTAssertEqual(rig.touch.texts.count, 3)
        await assertThrows(.badPage) { _ = try await background { try c.parts(.card, .address("http://shop.test")) } }
        // Of two the owner chooses, and is asked then.
        try await addCard(m, "Other")
        rig.touch.choice = 0
        _ = try await background { try c.parts(.card, .address("https://shop.test")) }
        XCTAssertEqual(rig.touch.offered.last.map(Set.init), ["「Visa」", "「Other」"])
        XCTAssertEqual(rig.touch.texts.suffix(2).first, "Chromeから、shop.testのページに入力するカードを選んでください")
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { _ = try await background { try c.parts(.address, .address("https://shop.test")) } }
    }

    /// Every page can ask, so not even that there is one may be learned.
    func testNoPageLearnsWhetherThereIsACard() async throws {
        let m = try await ready(), c = fill(.chromeHost)
        for wanted in [Wanted.card, .address] {
            var r = try await find(c, wanted)
            XCTAssertEqual(r.ready, .yes)
            await assertThrows(.badPage) { _ = try await self.find(c, wanted, .address("http://example.test")) }
            await assertThrows(.notFound) { _ = try await background { try c.parts(wanted, Self.page) } }
            try await addCard(m)
            r = try await find(c, wanted)
            XCTAssertEqual(r.ready, .yes)
            XCTAssertEqual(r.choices, [])
            try await m.delete(try item(m, "Visa"))
        }
        XCTAssertEqual(rig.touch.texts.filter { $0.contains("入力") }, [])
    }

    func testAYesThatOpensTheVaultFillsNoCardYet() async throws {
        let m = try await ready()
        try await addCard(m)
        await locked(m)
        let c = fill(.chromeHost)
        _ = try await background { try c.parts(.card, .address("https://shop.test")) }
        XCTAssertEqual(rig.touch.texts.suffix(2), [
            "Chromeから、shop.testのページにカードを入力するため、保管庫のロックを解除（この後、もう一度確認します）",
            "Chromeから、shop.testのページに、「Visa」のカードの番号、有効期限、セキュリティコード、名前を入力",
        ])
    }

    func testACardIsChosenInTheSearchLikeAnythingElse() async throws {
        let m = try await ready(), q = m.quick
        try await addCard(m)
        let asked = await searching(.card, .address("https://shop.test"))
        q.begin()
        await q.lookForPage()
        XCTAssertEqual(q.found.first?.title, "Visa")
        XCTAssertTrue(q.fits)
        _ = await q.fill()
        guard case .parts(let all) = try await asked.value else { return XCTFail("no card") }
        XCTAssertEqual(all["cc-csc"], "123")
    }

    func testNamesInTheListCannotMislead() async throws {
        let m = try await opened()
        try await add(m, "a\u{202e}b\n", Site(url: "https://example.test"), user: "x\u{200b}y")
        let c = fill(.autofill)
        let r = try await find(c)
        XCTAssertEqual(r.choices.map(\.title), ["ab"])
        XCTAssertEqual(r.choices.map(\.username), ["xy"])
        let got = try await filled(c)
        XCTAssertEqual(got[0], "x\u{200b}y", "what is filled in is the real one")
    }

    // MARK: The search from Chrome's toolbar

    /// Asks as Chrome does, and returns once the window is wanted.
    private func searching(_ wanted: Wanted? = .password, _ page: FillClient.Page = page, _ c: FillClient? = nil) async -> Task<FillClient.Found, any Error> {
        let c = c ?? fill(.chromeHost)
        var opened = false
        rig.agent.openSearch = { opened = true }
        let t = Task { try await background { try c.search(wanted, page) } }
        await eventually { opened }
        return t
    }

    func testWhatIsChosenInTheSearchIsFilledInAfterAYes() async throws {
        let m = try await ready(), q = m.quick
        let asked = await searching()
        q.begin()
        XCTAssertNil(q.page)
        XCTAssertEqual(q.found.map(\.title), ["Elsewhere", "Example"])
        await q.lookForPage()
        XCTAssertEqual(q.page?.site, "example.test")
        XCTAssertEqual(q.found.map(\.title), ["Example", "Elsewhere"], "what fits comes first")
        XCTAssertTrue(q.fits)
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()
        let done = await q.fill()
        XCTAssertTrue(done)
        q.end() // as the window does then
        let got = try await asked.value
        XCTAssertEqual(got, .login(username: "me", password: "secret of Example"))
        XCTAssertEqual(rig.touch.texts, ["Chromeから、example.testのページに、「Example」（ユーザー名「me」）のユーザー名とパスワードを入力"])
        XCTAssertNil(rig.clipboard.text)
        // A code goes the same way.
        let code = await searching(.code)
        q.begin()
        await q.lookForPage()
        _ = await q.fill()
        guard case .code(let digits) = try await code.value else { return XCTFail("no code") }
        XCTAssertEqual(digits.count, 6)
    }

    func testWhatDoesNotFitThePageCanOnlyBeCopied() async throws {
        let m = try await ready(), q = m.quick
        let asked = await searching()
        q.begin()
        await q.lookForPage()
        q.search = "elsewhere"
        XCTAssertFalse(q.fits)
        let filled = await q.fill()
        XCTAssertFalse(filled)
        // Not even if the window were to ask for it.
        let other = try item(m, "Elsewhere")
        try await m.fillSearched(other)
        await assertThrows(.notFound) { _ = try await asked.value }
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()

        let nowhere = await searching(.password, .address("https://nowhere.test"))
        q.begin()
        await q.lookForPage()
        XCTAssertEqual(q.page, .init(site: "nowhere.test", items: []))
        XCTAssertEqual(q.found.count, 2)
        let copied = await q.copy(.secret)
        XCTAssertTrue(copied)
        q.end()
        let got = try await nowhere.value
        XCTAssertEqual(got, .nothing, "the page does not hear what was copied")
    }

    func testASearchThatIsClosedOrReplacedGivesNothing() async throws {
        let m = try await ready(), q = m.quick
        let first = await searching(), second = await searching(nil, .address(""))
        var got = try await first.value
        XCTAssertEqual(got, .nothing)
        q.begin()
        await q.lookForPage()
        XCTAssertNil(q.page, "it came from no page")
        q.end()
        got = try await second.value
        XCTAssertEqual(got, .nothing)

        // The page goes while the owner is still looking.
        let c = fill(.chromeHost), left = await searching(.password, Self.page, c)
        q.begin()
        await q.lookForPage()
        XCTAssertTrue(q.fits)
        c.cancel()
        await assertThrows(.unreachable) { _ = try await left.value }
        let client = VaultClient(rig.transport()), look = try await background { try client.look(again: false) }
        let s = try XCTUnwrap(look.open)
        for _ in 0..<500 {
            if try await background({ try client.searched(s) }) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let done = await q.fill()
        XCTAssertFalse(done)
        XCTAssertEqual(q.asking.outcome, .refused("ページがなくなったため、何も入力していません"))
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()
    }

    func testANoAfterTheSearchFillsNothing() async throws {
        let m = try await ready(), q = m.quick
        rig.touch.owner = .no
        let asked = await searching()
        q.begin()
        await q.lookForPage()
        _ = await q.fill()
        await assertThrows(.notConfirmed) { _ = try await asked.value }
        assertNothingFilled()
        let other = fill(.autofill), safari = fill(.safari)
        for c in [other, safari] { await assertThrows(.notAllowed) { _ = try await background { try c.search(.password, Self.page) } } }
    }

    func testASearchWaitsForALockedVault() async throws {
        let m = try await ready(), q = m.quick
        await locked(m)
        let asked = await searching()
        await q.lookForPage()
        XCTAssertNil(q.page, "a locked vault does not say what it holds")
        try await m.unlock(.password(password))
        q.begin()
        await q.lookForPage()
        XCTAssertTrue(q.fits)
        _ = await q.fill()
        let got = try await asked.value
        XCTAssertEqual(got, .login(username: "me", password: "secret of Example"))
    }

    private func save(_ user: String, _ password: String, _ page: FillClient.Page = page, from p: Program = .chromeHost) async throws {
        let c = fill(p)
        try await background { try c.save(page, username: user, password: password) }
    }

    func testWhatWasTypedReplacesThePasswordOfTheSameUserName() async throws {
        let m = try await ready()
        try await save("ME", "typed")
        XCTAssertEqual(rig.touch.texts, ["「Example」（ユーザー名「me」）のパスワードを、Chromeのexample.testのページで入力したものに変更（前のものは項目の中に残ります）"])
        let got = try await filled(fill(.chromeHost))
        XCTAssertEqual(got, ["me", "typed"])
        await eventually { m.items.contains { $0.shelf.earlier.count == 1 } }
        XCTAssertEqual(m.items.count, 2)
        XCTAssertEqual(try item(m, "Example").shelf.earlier.count, 1)
        XCTAssertTrue(try item(m, "Example").hasCode, "nothing else changes")
        // The same one again: the owner is asked, as always, so that the browser cannot find out what is saved.
        try await save("me", "typed")
        XCTAssertEqual(rig.touch.texts.count, 3)
        XCTAssertEqual(rig.engine.done.withLock { $0.filter { $0 == .edit }.count }, 1)
    }

    func testAnotherUserNameIsSavedAsANewItem() async throws {
        let m = try await ready()
        try await save("you", "typed", .address("https://example.test/welcome"))
        XCTAssertEqual(rig.touch.texts, ["Chromeのexample.testのページで入力したパスワードを、ユーザー名「you」の新しい項目として保存"])
        await eventually { m.items.count == 3 }
        let new = try item(m, "example.test")
        XCTAssertEqual([new.username, new.sites.first?.url], ["you", "https://example.test"])
        XCTAssertEqual(m.items.count, 3)
        rig.touch.choice = 1
        let c = fill(.chromeHost)
        _ = try await filled(c)
        XCTAssertEqual(rig.touch.offered.last?.count, 2)
    }

    func testAPasswordWithoutANameMayBeForAnyItemOfThePage() async throws {
        let m = try await ready()
        try await save("", "typed")
        XCTAssertEqual(rig.touch.offered, [], "only one fits")
        try await add(m, "Second", Site(url: "https://example.test"), user: "you")
        try await save("", "typed")
        XCTAssertEqual(rig.touch.offered.count, 1)
        XCTAssertEqual(rig.touch.texts.count, 3, "choosing is not a yes")
        try await save("", "typed", .address("https://new.test"))
        XCTAssertEqual(rig.touch.texts.last, "Chromeのnew.testのページで入力したパスワードを、ユーザー名なしの新しい項目として保存")
    }

    /// Which browser it was is said as it is: the owner compares it with what is on the screen.
    func testSafariMaySaveAndFillsInNoLogin() async throws {
        let m = try await ready()
        try await save("me", "typed", from: .safari)
        try await save("you", "typed", from: .safari)
        XCTAssertEqual(rig.touch.texts, [
            "「Example」（ユーザー名「me」）のパスワードを、Safariのexample.testのページで入力したものに変更（前のものは項目の中に残ります）",
            "Safariのexample.testのページで入力したパスワードを、ユーザー名「you」の新しい項目として保存",
        ])
        await eventually { m.items.count == 3 }
        let c = fill(.safari)
        let found = try await find(c)
        XCTAssertEqual([found.ready == .yes, found.choices.isEmpty], [true, true], "only that there is something")
        await assertThrows(.badRequest) { _ = try await self.find(c, .code) }
        await assertThrows(.badRequest) { _ = try await self.find(c, .password, .host("example.test")) }
        await assertThrows(.badRequest) { _ = try await self.filled(c) }
        await assertThrows(.badRequest) { _ = try await background { try c.code(Self.page) } }
        XCTAssertEqual(rig.touch.texts.count, 2, "nobody is asked")
        XCTAssertEqual(rig.engine.count(.fill), 0)
    }

    func testAPasswordMadeInABrowserIsKeptWithoutAQuestionButNotWhileLocked() async throws {
        let m = try await ready()
        for p in [Program.chromeHost, .safari] {
            let c = fill(p)
            try await background { try c.keepMade(Self.page, password: "made in \(p)") }
        }
        let all = try await m.made()
        XCTAssertEqual(all.map(\.site), ["https://example.test", "https://example.test"])
        XCTAssertEqual(rig.touch.texts, [])
        let other = fill(.autofill)
        await assertThrows(.notAllowed) { try await background { try other.keepMade(Self.page, password: "x") } }
        await m.locked()
        let c = fill(.chromeHost)
        await assertThrows(.openGluon) { try await background { try c.keepMade(Self.page, password: "x") } }
        XCTAssertEqual(rig.touch.texts, [], "nothing is opened for it")
    }

    func testSafariFillsInACardAfterAYesThatNamesIt() async throws {
        let m = try await ready()
        try await addCard(m)
        let c = fill(.safari), shop = FillClient.Page.address("https://shop.test")
        let found = try await find(c, .card, shop)
        XCTAssertEqual(found.ready, .yes)
        let card = try await background { try c.parts(.card, shop) }
        XCTAssertEqual(card["cc-csc"], "123")
        XCTAssertEqual(rig.touch.texts, ["Safariから、shop.testのページに、「Visa」のカードの番号、有効期限、セキュリティコード、名前を入力"])
        await assertThrows(.notFound) { _ = try await background { try c.parts(.address, shop) } }
        // Of two the owner chooses.
        try await addCard(m, "Other")
        rig.touch.choice = 0
        _ = try await background { try c.parts(.card, shop) }
        XCTAssertEqual(rig.touch.offered.last.map(Set.init), ["「Visa」", "「Other」"])
    }

    /// Whoever holds the frame decides what it is for, so the owner sees both.
    func testForAFrameInAPageOfAnotherSiteBothAreNamed() async throws {
        let m = try await ready()
        try await addCard(m)
        for p in [Program.chromeHost, .safari] {
            let c = fill(p)
            _ = try await background { try c.parts(.card, .embedded("https://pay.test", in: "https://shop.test/cart")) }
            XCTAssertEqual(rig.touch.texts.last, "\(p == .safari ? "Safari" : "Chrome")から、pay.test（shop.testのページに埋め込まれた枠）のページに、「Visa」のカードの番号、有効期限、セキュリティコード、名前を入力")
            for outer in ["http://shop.test", "null", ""] {
                await assertThrows(.badPage, outer) { _ = try await background { try c.parts(.card, .embedded("https://pay.test", in: outer)) } }
            }
        }
        XCTAssertEqual(rig.touch.texts.count, 2)
        // A login is that of the frame, never that of the page around it.
        let chrome = fill(.chromeHost)
        let got = try await filled(chrome, .embedded("https://example.test", in: "https://shop.test"))
        XCTAssertEqual(got.first, "me")
        XCTAssertEqual(rig.touch.texts.last, "Chromeから、example.test（shop.testのページに埋め込まれた枠）のページに、「Example」（ユーザー名「me」）のユーザー名とパスワードを入力")
        await assertThrows(.notFound) { _ = try await self.filled(chrome, .embedded("https://pay.test", in: "https://example.test")) }
        // The other programs never see such a frame, and only to fill it in does it matter.
        await assertThrows(.badRequest) { _ = try await self.filled(self.fill(.autofill), .embedded("https://example.test", in: "https://shop.test")) }
        await assertThrows(.badRequest) { _ = try await self.find(chrome, .card, .embedded("https://pay.test", in: "https://shop.test")) }
    }

    func testTheProgramInSafariPassesOnOnlyWhatItMay() async throws {
        let m = try await ready()
        let transport = rig.transport(as: .safari), made = Mutex(0)
        let s = SafariSaver { made.withLock { $0 += 1 }; return FillClient(transport) }
        func ask(_ more: [String: String]) async throws -> [String: String] {
            try await background { s.answer(["origin": "https://example.test", "talk": "7", "call": "1"].merging(more) { $1 }) }
        }
        let refused = ["error": "refused"]
        for wrong in [
            ["op": "fill", "kind": "password"], ["op": "fill", "kind": "otp"], ["op": "search", "kind": "card"], ["op": "fill", "kind": "password", "outer": "https://shop.test"], ["op": "available"], ["op": "cancel"], ["op": "list", "kind": "password"],
            ["op": "save", "user": "me"], ["op": "save", "user": "me", "password": String(repeating: "x", count: 5000)],
        ] {
            let got = try await ask(wrong)
            XCTAssertEqual(got, refused, "\(wrong)")
        }
        XCTAssertEqual(s.answer(["op": "save"]), refused, "without a name for the question")
        XCTAssertEqual(s.answer([:]), refused)
        var got = try await ask(["op": "available", "kind": "password", "talk": "1"])
        XCTAssertEqual(got["state"], "reload")
        got = try await ask(["op": "available", "kind": "password", "talk": "8"])
        XCTAssertEqual(got["state"], "update")
        XCTAssertEqual(made.withLock { $0 }, 0, "the agent has heard nothing")
        got = try await ask(["op": "available", "kind": "password"])
        XCTAssertEqual(got, ["state": "yes"])
        got = try await ask(["op": "save", "user": "new", "password": "typed"])
        XCTAssertEqual(got, ["saved": "yes"])
        await eventually { m.items.count == 3 }
        try await addCard(m)
        got = try await ask(["op": "fill", "kind": "card", "outer": "https://shop.test"])
        XCTAssertEqual(got["cc-number"], "4111111111111111")
        XCTAssertEqual(rig.touch.texts.last, "Safariから、example.test（shop.testのページに埋め込まれた枠）のページに、「Visa」のカードの番号、有効期限、セキュリティコード、名前を入力")
    }

    func testAPageInSafariThatLeavesTakesItsQuestionBack() async throws {
        let m = try await ready()
        let transport = rig.transport(as: .safari), s = SafariSaver { FillClient(transport) }
        rig.touch.owner = .silent
        let question = Task { try await background { s.answer(["op": "save", "origin": "https://example.test", "user": "you", "password": "typed", "talk": "7", "call": "7"]) } }
        await eventually { self.rig.touch.texts.count == 1 }
        XCTAssertEqual(s.answer(["op": "cancel", "call": "8"]), [:], "another question")
        XCTAssertEqual(rig.touch.cancelled, 0)
        XCTAssertEqual(s.answer(["op": "cancel", "call": "7"]), [:])
        let got = try await question.value
        XCTAssertEqual(got, ["error": "refused"])
        await eventually { self.rig.touch.cancelled == 1 }
        XCTAssertEqual(m.items.count, 2)
    }

    func testNothingIsSavedWithoutAYesOrForAnybodyElse() async throws {
        _ = try await ready()
        await assertThrows(.notAllowed) { try await self.save("me", "typed", from: .autofill) }
        await assertThrows(.badPage) { try await self.save("me", "typed", .address("http://example.test")) }
        await assertThrows(.badRequest) { try await self.save("me", "") }
        await assertThrows(.badRequest) { try await self.save("me", String(repeating: "x", count: 513)) }
        await assertThrows(.badRequest) { try await self.save("me", "typed", .host("example.test")) }
        XCTAssertEqual(rig.touch.texts, [])
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await self.save("me", "typed") }
        await assertThrows(.notConfirmed) { try await self.save("you", "typed") }
        XCTAssertEqual(rig.engine.done.withLock { $0.filter { [.edit, .reveal].contains($0) } }, [])
        XCTAssertEqual(rig.engine.done.withLock { $0.filter { $0 == .add }.count }, 2, "only those from before")
    }

    func testALockedVaultIsOpenedFirstAndThenAskedAboutTheItem() async throws {
        let m = try await ready()
        await locked(m)
        try await save("me", "typed")
        XCTAssertEqual(rig.touch.texts.suffix(2), [
            "Chromeのexample.testのページで入力したパスワードを保存するために、保管庫のロックを解除（この後、もう一度確認します）",
            "「Example」（ユーザー名「me」）のパスワードを、Chromeのexample.testのページで入力したものに変更（前のものは項目の中に残ります）",
        ])
    }

    func testAnotherPageGetsNothingAndNobodyIsAsked() async throws {
        let m = try await ready()
        let id = try item(m, "Example").id
        for page in ["https://example.test.evil.test", "https://examp1e.test", "https://ex\u{430}mple.test", "https://a.example.test", "https://example.test:444",
                     "https://evil.test\\@example.test", "https://evil.test/https://example.test"] {
            await assertThrows(.notFound, page) { _ = try await self.filled(self.fill(.chromeHost), .address(page)) }
            await assertThrows(.notFound, page) { _ = try await self.filled(self.fill(.autofill), .address(page), id) }
        }
        for page in [FillClient.Page.address("http://example.test"), .address("null"), .address(""), .address("https://me@example.test"), .host("https://example.test")] {
            await assertThrows(.badPage) { _ = try await self.filled(self.fill(.autofill), page, id) }
        }
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()
    }

    func testAnItemOfAnotherPageCannotBeNamed() async throws {
        let m = try await ready()
        for id in [try item(m, "Elsewhere").id, Data(count: 16), Data()] {
            await assertThrows(.notFound) { _ = try await self.filled(self.fill(.autofill), Self.page, id) }
        }
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()
    }

    func testAnotherAddressOfTheSameSiteIsShownBesideThePage() async throws {
        let m = try await opened()
        try await add(m, "Whole", Site(url: "https://login.example.com", wholeSite: true))
        let page = FillClient.Page.address("https://shop.example.com")
        let got = try await filled(fill(.chromeHost), page)
        XCTAssertEqual(got[1], "secret of Whole")
        let question = "Chromeから、shop.example.comのページに、login.example.com用に保存した「Whole」（ユーザー名「me」）のユーザー名とパスワードを入力"
        XCTAssertEqual(rig.touch.texts, [question])
        // Also when the vault has just been opened for this: that question could not say it.
        await locked(m)
        _ = try await filled(fill(.chromeHost), page)
        XCTAssertEqual(rig.touch.texts.suffix(2), [
            "Chromeから、shop.example.comのページにユーザー名とパスワードを入力するため、保管庫のロックを解除（合う項目が1つなら、そのまま入力）", question,
        ])
    }

    /// It may be plain http, or another service at another port of the same host.
    func testAHostAloneIsCalledUnknownAndNeverFilledByTheYesThatOpens() async throws {
        let m = try await ready()
        _ = try await filled(fill(.autofill), .host("Example.TEST."))
        XCTAssertEqual(rig.touch.texts, ["Safariなどの自動入力から、example.test（httpsかどうかと、ポート番号は不明）のページに、「Example」（ユーザー名「me」）のユーザー名とパスワードを入力"])
        let question = rig.touch.texts[0]
        await locked(m)
        _ = try await filled(fill(.autofill), .host("example.test"))
        XCTAssertEqual(rig.touch.texts.suffix(2), [
            "Safariなどの自動入力から、example.test（httpsかどうかと、ポート番号は不明）のページにユーザー名とパスワードを入力するため、保管庫のロックを解除", question,
        ])
    }

    func testOnlyThisMacMayUsePlainHTTP() async throws {
        let m = try await opened()
        try await add(m, "Local", Site(url: "http://localhost:3000"), user: "")
        let got = try await filled(fill(.chromeHost), .address("http://localhost:3000"))
        XCTAssertEqual(got[1], "secret of Local")
        XCTAssertEqual(rig.touch.texts, ["Chromeから、http://localhost:3000のページに、「Local」のパスワードを入力"])
        await assertThrows(.notFound) { _ = try await self.filled(self.fill(.chromeHost), .address("http://localhost:3001")) }
    }

    // MARK: Several items

    func testTheOwnerChoosesInOurWindowForChrome() async throws {
        let m = try await ready()
        try await add(m, "First", Site(url: "https://example.com"))
        try await add(m, "Second", Site(url: "https://login.example.com", wholeSite: true), user: "you")
        let names = ["「First」（ユーザー名「me」）", "「Second」（ユーザー名「you」）、login.example.com用"]
        for n in 0..<2 {
            rig.touch.choice = n
            let got = try await filled(fill(.chromeHost), .address("https://example.com"))
            let offered = try XCTUnwrap(rig.touch.offered.last)
            XCTAssertEqual(Set(offered), Set(names), "nothing else")
            let (title, user) = offered[n] == names[0] ? ("First", "me") : ("Second", "you")
            XCTAssertEqual(got, [user, "secret of \(title)"])
            XCTAssertEqual(rig.touch.texts.count, 2 * (n + 1), "choosing is not a yes")
            XCTAssertEqual(rig.touch.texts[2 * n], "Chromeから、example.comのページに入力するユーザー名とパスワードを選んでください")
            XCTAssertTrue(rig.touch.texts[2 * n + 1].contains("「\(title)」（ユーザー名「\(user)」）"))
        }

        rig.touch.choice = 7
        await assertThrows(.notConfirmed) { _ = try await self.filled(self.fill(.chromeHost), .address("https://example.com")) }
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { _ = try await self.filled(self.fill(.chromeHost), .address("https://example.com")) }
        XCTAssertEqual(rig.engine.count(.fill), 2)
    }

    func testTheExtensionChoosesByWhatItWasShown() async throws {
        let m = try await ready()
        try await add(m, "Second", Site(url: "https://example.test"), user: "you")
        let c = fill(.autofill)
        await assertThrows(.chooseOne) { _ = try await self.filled(c) }
        let r = try await find(c)
        XCTAssertEqual(Set(r.choices.map(\.title)), ["Example", "Second"])
        let got = try await filled(c, Self.page, r.choices.first { $0.title == "Second" }?.item)
        XCTAssertEqual(got, ["you", "secret of Second"])
        XCTAssertEqual(rig.touch.texts, ["Safariなどの自動入力から、example.testのページに、「Second」（ユーザー名「you」）のユーザー名とパスワードを入力"])
        XCTAssertEqual(rig.touch.offered, [])
    }

    func testALockOrLeavingWhileChoosingEndsIt() async throws {
        let m = try await ready()
        try await add(m, "Second", Site(url: "https://example.test"))
        let rig = rig!
        rig.touch.answersLate = true
        rig.touch.meanwhile = { rig.agent.lock() }
        await assertThrows(.sessionExpired) { _ = try await self.filled(self.fill(.chromeHost)) }
        rig.touch.meanwhile = nil
        await eventually { m.phase == .locked } // or the news of the lock would end the next unlock
        try await m.unlock(.password(password))
        let c = fill(.chromeHost)
        rig.touch.meanwhile = {
            rig.touch.meanwhile = nil
            c.cancel()
            try await Task.sleep(for: .milliseconds(300))
        }
        await assertThrows(.unreachable) { _ = try await self.filled(c) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(rig.touch.texts.count, 2, "no question follows")
        assertNothingFilled()
    }

    // MARK: Whatever happens during the question

    func testNothingIsFilledWithoutAYes() async throws {
        _ = try await ready()
        for owner in [FakeTouch.Owner.no, .wrongFinger] {
            rig.touch.owner = owner
            for p in [Program.chromeHost, .autofill] { await assertThrows(.notConfirmed) { _ = try await self.filled(self.fill(p)) } }
        }
        assertNothingFilled()
    }

    func testNothingIsFilledIfSomethingHappensInBetween() async throws {
        let m = try await ready()
        let rig = rig!
        let one = try item(m, "Example")
        rig.touch.answersLate = true

        rig.touch.meanwhile = { rig.clock.advance(.seconds(30)) }
        await assertThrows(.notConfirmed, "too late") { _ = try await self.filled(self.fill(.chromeHost)) }

        // Past the agent, as nothing can change an item while a question is open.
        rig.touch.meanwhile = {
            let look = try await background { [t = rig.transport()] in try VaultClient(t).look(again: false) }
            var p = Patch()
            p.sites = [Site(url: "https://other.test")]
            let edit = Message.of(.number(try XCTUnwrap(look.open).number), .bytes(Data(count: 16)), .bytes(one.id), .bytes(one.revision), p.value)
            _ = try RustVault().call(rig.engine.handle.withLock { $0 }, .edit, edit)
        }
        await assertThrows(.revisionConflict, "edited") { _ = try await self.filled(self.fill(.chromeHost)) }

        try await add(m, "Another", Site(url: "https://example.test"))
        rig.touch.meanwhile = { rig.agent.lock() }
        await assertThrows(.sessionExpired, "locked") { _ = try await self.filled(self.fill(.autofill)) }

        rig.touch.meanwhile = nil
        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        rig.touch.meanwhile = {
            rig.touch.meanwhile = nil
            rig.agent.lock()
            await self.eventually { m.phase == .locked }
            try await m.unlock(.password(password))
        }
        await assertThrows(.sessionExpired, "another session") { _ = try await self.filled(self.fill(.autofill)) }
        assertNothingFilled()
    }

    func testAnItemEditedJustBeforeItIsHandedOverIsNot() async throws {
        let m = try await ready()
        let (one, engine) = (try item(m, "Example"), rig.engine)
        let look = try await background { [t = rig.transport()] in try VaultClient(t).look(again: false) }
        let session = try XCTUnwrap(look.open).number
        engine.before.withLock {
            $0 = { op in
                guard op == .fill else { return }
                var p = Patch()
                p.sites = [Site(url: "https://other.test")]
                let edit = Message.of(.number(session), .bytes(Data(count: 16)), .bytes(one.id), .bytes(one.revision), p.value)
                _ = try? RustVault().call(engine.handle.withLock { $0 }, .edit, edit)
            }
        }
        await assertThrows(.revisionConflict) { _ = try await self.filled(self.fill(.chromeHost)) }
        assertNothingFilled()
    }

    func testAQuestionNobodyAnswersEnds() async throws {
        _ = try await ready(promptLimit: .milliseconds(100))
        rig.touch.owner = .silent
        for p in [Program.chromeHost, .autofill] { await assertThrows(.notConfirmed) { _ = try await self.filled(self.fill(p)) } }
        XCTAssertEqual(rig.touch.cancelled, 2)
        assertNothingFilled()
    }

    func testAClientThatGivesUpTakesItsQuestionWithIt() async throws {
        let m = try await ready()
        rig.touch.owner = .silent
        for p in [Program.chromeHost, .autofill] {
            let c = fill(p), asked = rig.touch.texts.count
            let answer = Task { try await self.filled(c) }
            await eventually { self.rig.touch.texts.count == asked + 1 }
            // Meanwhile nobody else can ask, and nobody waits in line.
            await assertThrows(.promptOpen) { _ = try await self.filled(self.fill(p)) }
            c.cancel()
            await assertThrows(.unreachable) { _ = try await answer.value }
            await eventually { self.rig.touch.cancelled == asked + 1 }
        }
        assertNothingFilled()
        XCTAssertEqual(m.phase, .open)
    }

    func testEachProgramHasItsOwnCountOfCancels() async throws {
        let m = try await ready()
        rig.touch.owner = .no
        for _ in 0..<3 { await assertThrows(.notConfirmed) { _ = try await self.filled(self.fill(.chromeHost)) } }
        rig.touch.owner = .yes
        let asked = rig.touch.texts.count
        await assertThrows(.tooManyCancels) { _ = try await self.filled(self.fill(.chromeHost)) }
        XCTAssertEqual(rig.touch.texts.count, asked)
        _ = try await filled(fill(.autofill))
        m.selection = try item(m, "Example").id
        try await m.reveal(.secret)
        rig.clock.advance(.seconds(5 * 60))
        _ = try await filled(fill(.chromeHost))
    }

    /// A program that takes its questions back is never told no, and could go on for ever.
    func testQuestionsWithoutAnAnswerAreCountedToo() async throws {
        let m = try await ready()
        func ask(_ n: Int) async throws {
            rig.touch.owner = .silent
            for _ in 0..<n {
                let c = fill(.chromeHost), before = rig.touch.cancelled
                let answer = Task { try await self.filled(c) }
                await eventually { self.rig.touch.texts.count > before }
                c.cancel()
                await assertThrows(.unreachable) { _ = try await answer.value }
                await eventually { self.rig.touch.cancelled > before }
                try await Task.sleep(for: .milliseconds(20)) // the gate counts it right after that
            }
            rig.touch.owner = .yes
        }
        try await ask(5)
        _ = try await filled(fill(.chromeHost)) // a yes starts a new count
        try await ask(5)
        rig.clock.advance(.seconds(5 * 60)) // and so does time
        try await ask(6)
        let asked = rig.touch.texts.count
        await assertThrows(.tooManyCancels) { _ = try await self.filled(self.fill(.chromeHost)) }
        XCTAssertEqual(rig.touch.texts.count, asked)
        // Nobody else pays for it.
        _ = try await filled(fill(.autofill))
        m.selection = try item(m, "Example").id
        try await m.reveal(.secret)
        rig.clock.advance(.seconds(5 * 60))
        _ = try await filled(fill(.chromeHost))
    }

    // MARK: Locked

    /// Also if nothing was filled in the end.
    func testAWindowShowsAndLocksAVaultThatAnotherProgramOpened() async throws {
        let m = try await ready()
        for page in [Self.page, .address("https://nowhere.test")] {
            await locked(m)
            XCTAssertEqual(m.phase, .locked)
            _ = try? await filled(fill(.chromeHost), page)
            await eventually { m.phase == .open }
            XCTAssertEqual(m.items.count, 2)
            m.lock()
            await eventually { self.rig.engine.ops.withLock { $0.last } == .lock }
            let r = try await find(fill(.autofill))
            XCTAssertEqual(r.ready, .locked)
        }
        // The news may have been missed. The locked screen looks for itself.
        let late = AppModel(Deaf(inner: rig.transport()))
        await late.start()
        XCTAssertEqual(late.phase, .locked)
        _ = try await filled(fill(.chromeHost))
        XCTAssertEqual(late.phase, .locked)
        await late.refreshTouchID()
        XCTAssertEqual(late.phase, .open)
    }
    private struct Deaf: VaultTransport {
        let inner: any VaultTransport
        func send(_ op: UInt32, _ request: consuming [UInt8], _ file: FileHandle?) throws -> VaultReply { try inner.send(op, request, file) }
        func onNews(_ act: @escaping @Sendable (AgentNews) -> Void) {}
    }

    /// The second yes opens nothing, so the item is asked for as usual, and the first one keeps its vault.
    func testTwoProgramsThatOpenItAtOnceDoNotDisturbEachOther() async throws {
        let m = try await ready()
        await locked(m)
        let (hold, before) = (Hold(rig, .unlockDevice), rig.engine.count(.lock))
        let first = Task { try await self.filled(self.fill(.chromeHost)) }
        await fulfillment(of: [hold.reached], timeout: 10)
        let second = Task { try await self.filled(self.fill(.autofill)) }
        await eventually { self.rig.touch.texts.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        hold.release()
        for t in [first, second] {
            let got = try await t.value
            XCTAssertEqual(got, ["me", "secret of Example"])
        }
        XCTAssertEqual(rig.touch.texts.count, 3)
        XCTAssertTrue(rig.touch.texts[2].contains("「Example」"))
        XCTAssertEqual(rig.engine.count(.lock), before, "only the window's")
    }

    /// The owner types the password in Gluon while a page's question is open.
    func testAFillGoesOnInAVaultThatTheWindowOpened() async throws {
        let m = try await ready()
        await locked(m)
        let rig = rig!
        rig.touch.meanwhile = {
            rig.touch.meanwhile = nil
            try await m.unlock(.password(password))
        }
        let got = try await filled(fill(.chromeHost))
        XCTAssertEqual(got[1], "secret of Example")
        XCTAssertEqual(rig.touch.texts.count, 2, "the first yes was for opening")
        XCTAssertEqual(rig.engine.count(.unlockDevice), 0)
        XCTAssertEqual(m.phase, .open)
        XCTAssertEqual(m.items.count, 2)
        m.selection = try item(m, "Example").id
        try await m.reveal(.secret)
    }

    func testOneYesOpensAndFills() async throws {
        let m = try await ready()
        for p in [Program.chromeHost, .autofill] {
            await locked(m)
            let asked = rig.touch.texts.count
            let got = try await filled(fill(p))
            XCTAssertEqual(got, ["me", "secret of Example"])
            XCTAssertEqual(rig.touch.texts.count, asked + 1)
        }
        XCTAssertEqual(rig.touch.texts[0], "Chromeから、example.testのページにユーザー名とパスワードを入力するため、保管庫のロックを解除（合う項目が1つなら、そのまま入力）")
        await locked(m)
        let c = fill(.chromeHost)
        _ = try await background { try c.code(Self.page) }
        XCTAssertEqual(rig.touch.texts.last, "Chromeから、example.testのページにワンタイムコードを入力するため、保管庫のロックを解除（合う項目が1つなら、そのまま入力）")
    }

    func testOpenedWithSeveralOrNoneAYesFillsNothingYet() async throws {
        let m = try await ready()
        try await add(m, "Second", Site(url: "https://example.test"))
        await locked(m)
        await assertThrows(.chooseOne) { _ = try await self.filled(self.fill(.autofill)) }
        XCTAssertEqual(rig.touch.texts.count, 1)
        let r = try await find(fill(.autofill))
        XCTAssertEqual(r.choices.count, 2, "now it is open")
        assertNothingFilled()

        await locked(m)
        _ = try await filled(fill(.chromeHost))
        XCTAssertEqual(rig.touch.texts.count, 4, "unlock, choose, confirm")
        await locked(m)
        await assertThrows(.notFound) { _ = try await self.filled(self.fill(.chromeHost), .address("https://nowhere.test")) }
        XCTAssertEqual(rig.engine.count(.fill), 1)
    }

    func testWithoutTouchIDTheAnswerIsToOpenGluon() async throws {
        let m = try await ready()
        await locked(m)
        rig.touch.fingers = nil
        for p in [Program.chromeHost, .autofill] {
            let r = try await find(fill(p))
            XCTAssertEqual(r.ready, .openGluon)
            await assertThrows(.openGluon) { _ = try await self.filled(self.fill(p)) }
        }
        XCTAssertEqual(rig.touch.texts, [])
        // Nor before anybody has opened a window.
        let agentAlone = newRig()
        let r = try await find(FillClient(agentAlone.transport(as: .chromeHost)))
        XCTAssertEqual(r.ready, .openGluon)
        assertNothingFilled()
    }

    func testWhatIsWrongWithTheVaultIsNotForBrowsers() async throws {
        let m = try await ready()
        await locked(m)
        rig.engine.failing.withLock { $0[.unlockDevice] = .rollbackRejected }
        await assertThrows(.openGluon) { _ = try await self.filled(self.fill(.chromeHost)) }
        assertNothingFilled()
    }

    func testNothingIsFilledIfOpeningIsDisturbed() async throws {
        let m = try await ready()
        let rig = rig!
        rig.touch.answersLate = true
        await locked(m)
        rig.touch.meanwhile = { rig.agent.lock() }
        await assertThrows(.notConfirmed) { _ = try await self.filled(self.fill(.chromeHost)) }
        rig.touch.meanwhile = nil

        /// The vault has opened. This happens before the item is handed over.
        func afterwards(_ expected: Failure, _ why: String, _ act: @escaping @MainActor @Sendable () -> Void) async {
            await locked(m)
            rig.engine.after.withLock { $0 = { if $0 == .match { DispatchQueue.main.sync { MainActor.assumeIsolated(act) } } } }
            await assertThrows(expected, why) { _ = try await self.filled(self.fill(.chromeHost)) }
            rig.engine.after.withLock { $0 = nil }
        }
        await afterwards(.sessionExpired, "locked") { rig.agent.lock() }
        await afterwards(.notConfirmed, "too late") { rig.clock.advance(.seconds(30)) }
        await locked(m)
        let c = fill(.chromeHost)
        rig.engine.after.withLock {
            $0 = { op in
                guard op == .match else { return }
                c.cancel()
                usleep(300_000)
            }
        }
        await assertThrows(.unreachable, "left") { _ = try await self.filled(c) }
        rig.engine.after.withLock { $0 = nil }
        for _ in 0..<2 { _ = try await find(fill(.chromeHost)) } // the second one is surely behind it in the queue
        assertNothingFilled()
    }

    // MARK: Nothing else

    func testAProgramThatFillsCanDoNothingElse() async throws {
        let m = try await ready()
        let one = try item(m, "Example")
        let look = try await background { [t = rig.transport()] in try VaultClient(t).look(again: false) }
        // Even with everything that only a window can know.
        let s = Value.number(try XCTUnwrap(look.open).number)
        rig.engine.ops.withLock { $0 = [] }
        let numbers = Op.allCases.map(\.rawValue) + AgentOp.allCases.filter { $0 != .hello }.map(\.rawValue) + [0, 2000, 2009, .max]
        for p in [Program.chromeHost, .autofill] {
            let t = rig.transport(as: p)
            for n in numbers {
                for values in [[], [s], [s, .bytes(one.id), .number(1), .number(0)]] as [[Value]] {
                    await assertThrows(.notAllowed, "\(p) \(n)") { try await self.send(t, n, values) }
                }
            }
        }
        XCTAssertEqual(rig.engine.ops.withLock { $0 }, [])
        XCTAssertEqual(rig.touch.texts, [])
        XCTAssertEqual(m.phase, .open)
        XCTAssertNil(rig.clipboard.text)
    }

    func testMessagesInAnyOtherFormAreRefused() async throws {
        let m = try await ready()
        let (id, page) = (Value.bytes(try item(m, "Example").id), Value.text("https://example.test"))
        let fillOp = FillOp.fill.rawValue, findOp = FillOp.find.rawValue
        let both: [(UInt32, [Value])] = [
            (findOp, []), (findOp, [.number(1), .number(1)]), (findOp, [.number(5), .number(1), page]), (findOp, [.number(1), .number(3), page]), (fillOp, [.number(5), .number(1), page, .list([])]),
            (findOp, [.number(1), .number(1), id]), (fillOp, [.number(1), .number(1), page]), (fillOp, [.number(1), .number(1), page, id]),
            (fillOp, [.number(1), .number(1), page, .list([id, id])]), (fillOp, [.number(1), .number(1), page, .list([.text("x")])]),
        ]
        for p in [Program.chromeHost, .autofill] {
            let t = rig.transport(as: p)
            for (n, values) in both { await assertThrows(.badRequest, "\(p) \(n) \(values.count)") { try await self.send(t, n, values) } }
            await assertThrows(.badRequest, "a file") {
                try await self.send(t, findOp, [.number(1), .number(1), page], FileHandle(forReadingAtPath: "/dev/null"))
            }
        }
        for wanted in [UInt64(3), 4] { await assertThrows(.badRequest, "only beside a page") { try await self.send(self.rig.transport(as: .autofill), findOp, [.number(wanted), .number(1), page]) } }
        for frame in [page, .list([]), .list([page]), .list([page, page, page])] {
            await assertThrows(.badRequest, "a frame") { try await self.send(self.rig.transport(as: .chromeHost), fillOp, [.number(3), .number(4), frame, .list([])]) }
        }
        // Chrome always knows the address, and has never seen an item.
        let t = rig.transport(as: .chromeHost)
        for values in [[], [.number(1), page, .text("me")], [.number(1), page, .text("me"), id], [.number(1), page, .text(String(repeating: "x", count: 257)), .text("typed")], [.number(3), page, .text("me"), .text("typed")]] as [[Value]] {
            await assertThrows(.badRequest, "save \(values.count)") { try await self.send(t, FillOp.save.rawValue, values) }
        }
        for values in [[], [.number(0), .number(1), page], [.number(0), .number(2), .text("")], [.number(5), .number(1), page], [.number(1), .number(2), .text("example.test")], [.number(1), .number(1), page, .list([])]] as [[Value]] {
            await assertThrows(.badRequest, "search \(values.count)") { try await self.send(t, FillOp.search.rawValue, values) }
        }
        await assertThrows(.badRequest) { try await self.send(t, fillOp, [.number(1), .number(1), page, .list([id])]) }
        await assertThrows(.badRequest) { try await self.send(t, findOp, [.number(1), .number(2), .text("example.test")]) }
        XCTAssertEqual(rig.touch.texts, [])
        assertNothingFilled()
    }
    private func send(_ t: XPCTransport, _ op: UInt32, _ values: [Value], _ file: FileHandle? = nil) async throws {
        try await background {
            var bytes = [UInt8]()
            Value.list(values).write(to: &bytes)
            _ = try t.send(op, bytes, file)
        }
    }

    func testAnotherBuildIsNotTold() async throws {
        _ = try await ready()
        await assertThrows(.outdated) { _ = try await self.filled(FillClient(self.rig.transport(as: .chromeHost, build: "older"))) }
        XCTAssertEqual(rig.engine.count(.match), 0)
    }
}

/// The window itself, without showing it.
@MainActor final class PickerTests: XCTestCase {
    private func ask(_ p: Picker, _ act: @escaping @MainActor () -> Void) async throws -> Int {
        Task { act() } // runs once the picker waits
        return try await p.ask(show: false)
    }

    func testTheChosenOneIsTakenAlsoAmongEqualNames() async throws {
        let p = Picker("Which?", ["a", "b", "b"])
        XCTAssertEqual(p.names.itemTitles, ["a", "b", "b"])
        let at = try await ask(p) {
            p.names.selectItem(at: 2)
            p.next.performClick(nil)
        }
        XCTAssertEqual(at, 2)
    }

    func testEveryOtherEndIsNoChoice() async {
        let ends: [(@MainActor @Sendable (Picker) -> Void, PromptEnd)] = [
            ({ $0.stop.performClick(nil) }, .cancelled), ({ $0.panel.close() }, .cancelled), ({ $0.end(.failure(.withdrawn)) }, .withdrawn),
        ]
        for (end, expected) in ends {
            let p = Picker("Which?", ["a", "b"])
            do {
                _ = try await ask(p) { end(p) }
                XCTFail("chosen")
            } catch { XCTAssertEqual(error as? PromptEnd, expected) }
        }
        let late = Picker("Which?", ["a"])
        late.end(.failure(.withdrawn))
        do {
            _ = try await late.ask(show: false)
            XCTFail("shown after its end")
        } catch { XCTAssertEqual(error as? PromptEnd, .withdrawn) }
    }

    /// The parts of the shipped question, as the gate uses them.
    func testARealQuestionTakesItsWindowWithIt() async throws {
        struct Real: Touch {
            var fingers: Data? { nil }
            func makeKey() throws -> (key: Data, lock: P256.KeyAgreement.PublicKey) { throw PromptEnd.failed }
            func prompt() -> any Prompt { MacPrompt(showing: false) }
        }
        let gate = Gate(Real(), limit: .milliseconds(300), clock: { .now })
        for locked in [true, false] { // otherwise its time runs out
            do {
                _ = try await gate.ask(UUID(), .chromeHost) { p in
                    if locked { Task { gate.withdraw() } } // runs once the picker waits
                    return try await p.choose("Which?", from: ["a", "b"])
                }
                XCTFail("chosen")
            } catch { XCTAssertEqual(error as? PromptEnd, .withdrawn, "the gate is free again") }
        }
        let p = MacPrompt(showing: false)
        p.cancel()
        do {
            _ = try await p.choose("Which?", from: ["a"])
            XCTFail("chosen after its end")
        } catch { XCTAssertEqual(error as? PromptEnd, .withdrawn) }
        XCTAssertFalse(NSApplication.shared.windows.contains { $0 is NSPanel && $0.isVisible })
    }

    func testAnOpenListGoesWithItsWindow() {
        final class List: NSMenu {
            var ended = 0
            override func cancelTracking() { ended += 1 }
        }
        let p = Picker("Which?", ["a"]), list = List()
        p.names.menu = list
        p.end(.failure(.withdrawn))
        XCTAssertEqual(list.ended, 1)
    }

    /// It lies above a browser in full screen without bringing the agent to the front, and is not recorded.
    func testItIsSeenByTheOwnerAlone() {
        let p = Picker("Which?", ["a"]).panel
        XCTAssertTrue(p.styleMask.contains(.nonactivatingPanel) && p.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertEqual(p.sharingType, .none)
        XCTAssertFalse(p.hidesOnDeactivate)
        XCTAssertFalse(p.isVisible)
    }
}

/// For the pictures. Here, because a `Picker` is something else to SwiftUI.
@MainActor func questionPanel(_ dark: Bool) -> NSView {
    let p = Picker("mail.example.com に入力する項目を選んでください", ["Example Mail（hanako@example.com）", "Example Mail 2（me）"]).panel
    // One that is in front, as the real one is.
    let front = Offscreen(contentRect: p.contentLayoutRect, styleMask: .borderless, backing: .buffered, defer: true)
    front.isReleasedWhenClosed = false
    front.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    front.contentView = p.contentView
    kept.append(front)
    return front.contentView!
}
@MainActor private var kept: [NSWindow] = []
