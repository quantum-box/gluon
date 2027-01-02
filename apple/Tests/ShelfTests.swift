import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// Favorites, tags, the archive and earlier passwords, with the real vault behind them.
@MainActor final class ShelfTests: RigCase {
    private func filled() async throws -> AppModel {
        let m = try await opened()
        for t in ["Alpha", "Beta", "Gamma"] { try await m.add(.login, login(t, secret: "kT9#vLq2!xWz of \(t)", site: "https://example.com"), request: UUID()) }
        return m
    }
    private func item(_ m: AppModel, _ title: String) throws -> Item { try XCTUnwrap(m.items.first { $0.title == title }) }

    func testTheListShowsWhatWasChosen() async throws {
        let m = try await filled(), asked = rig.touch.texts.count
        await m.arrangeAsked(try item(m, "Beta")) { $0.favorite = true }
        await m.arrangeAsked(try item(m, "Gamma")) { $0.tags = ["仕事", "a"] }
        XCTAssertEqual(m.tags.count, 2)
        m.filter = .favorites
        XCTAssertEqual(m.shown.map(\.title), ["Beta"])
        XCTAssertEqual(m.listed, 1)
        m.filter = .tag("仕事")
        XCTAssertEqual(m.shown.map(\.title), ["Gamma"])
        m.search = "beta"
        XCTAssertEqual(m.shown, [], "only within what is shown")
        m.search = ""
        await m.arrangeAsked(try item(m, "Gamma")) { $0.tags = ["a"] }
        XCTAssertEqual(m.filter, .all, "nothing has that tag any more")
        m.search = "a"
        XCTAssertTrue(m.shown.contains { $0.title == "Gamma" })
        m.filter = .kind(.token)
        XCTAssertEqual(m.shown, [])
        try await m.add(.login, login("Delta"), request: UUID())
        XCTAssertEqual(m.filter, .all)
        XCTAssertEqual(m.selected?.title, "Delta", "what is new is always seen")
        XCTAssertEqual(rig.touch.texts.count, asked, "none of it is asked about")
        m.quick.begin()
        XCTAssertEqual(m.quick.found.first?.title, "Beta")
    }

    func testTheArchiveIsLeftOutEverywhereButThere() async throws {
        let m = try await filled()
        m.selection = try item(m, "Beta").id
        await m.archiveAsked(try item(m, "Beta"))
        XCTAssertEqual(m.shown.map(\.title), ["Alpha", "Gamma"])
        XCTAssertEqual(m.selected?.title, "Gamma", "goes on to the next one")
        m.quick.begin()
        XCTAssertEqual(m.quick.found.map(\.title), ["Alpha", "Gamma"])
        let suggested = try await m.suggestions()
        XCTAssertEqual(suggested.count, 2)
        m.filter = .archive
        XCTAssertEqual(m.shown.map(\.title), ["Beta"])
        await m.archiveAsked(try item(m, "Beta"))
        m.filter = .all
        XCTAssertEqual(m.shown.count, 3)
    }

    func testEarlierPasswordsAreShownAndDeletedOnlyAfterAYes() async throws {
        let m = try await filled()
        m.selection = try item(m, "Alpha").id
        var p = Patch()
        p.secret = "another one"
        try await m.edit(try item(m, "Alpha"), p)
        XCTAssertEqual(try item(m, "Alpha").shelf.earlier.count, 1)
        await m.showAsked(.earlier(0))
        XCTAssertEqual(m.revealed[.earlier(0)], "kT9#vLq2!xWz of Alpha")
        XCTAssertEqual(rig.touch.texts.last?.contains("前のパスワード"), true)
        rig.touch.owner = .no
        await m.forgetEarlierAsked(try item(m, "Alpha"))
        XCTAssertEqual(try item(m, "Alpha").shelf.earlier.count, 1)
        rig.touch.owner = .yes
        rig.clock.advance(Gate.cancelWindow)
        await m.forgetEarlierAsked(try item(m, "Alpha"))
        XCTAssertEqual(rig.touch.texts.last?.hasSuffix("の前の中身を削除"), true)
        XCTAssertEqual(try item(m, "Alpha").shelf.earlier, [])
        XCTAssertTrue(m.revealed.isEmpty)
    }

    func testWhatElseWasThereBeforeCanBeSeen() async throws {
        let m = try await filled()
        m.selection = try item(m, "Alpha").id
        let before = try item(m, "Alpha").username
        var p = Patch()
        p.username = "another name"
        try await m.edit(try item(m, "Alpha"), p)
        let now = try item(m, "Alpha")
        XCTAssertEqual(now.shelf.replaced.map(\.what), [.username])
        XCTAssertEqual(now.name(of: .replaced(0)), "ユーザー名")
        await m.showAsked(.replaced(0))
        XCTAssertEqual(m.revealed[.replaced(0)], before)
        XCTAssertEqual(rig.touch.texts.last?.contains("前の中身"), true)
        XCTAssertNotNil(now.dates)
    }

    func testTheTrashGivesBackUntilItIsEmptied() async throws {
        let m = try await filled(), asked = rig.touch.texts.count
        m.selection = try item(m, "Beta").id
        await m.trashAsked(try item(m, "Beta"))
        XCTAssertEqual(rig.touch.texts.count, asked, "it can be taken out again")
        XCTAssertEqual(m.shown.map(\.title), ["Alpha", "Gamma"])
        XCTAssertEqual(try item(m, "Beta").daysLeftInTrash(), 30)
        m.quick.begin()
        XCTAssertEqual(m.quick.found.map(\.title), ["Alpha", "Gamma"])
        let suggested = try await m.suggestions()
        XCTAssertEqual(suggested.count, 2)
        m.filter = .trash
        XCTAssertEqual(m.shown.map(\.title), ["Beta"])
        await m.trashAsked(try item(m, "Beta"))
        XCTAssertEqual(m.trash, [])
        await m.trashAsked(try item(m, "Beta"))
        rig.touch.owner = .no
        await m.emptyTrashAsked()
        XCTAssertEqual(m.trash.count, 1)
        rig.touch.owner = .yes
        rig.clock.advance(Gate.cancelWindow)
        await m.emptyTrashAsked()
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、ごみ箱の中身をすべて完全に削除")
        XCTAssertEqual(m.items.map(\.title), ["Alpha", "Gamma"])
    }

    /// Makes a vault with this name.
    private func space(_ m: AppModel, _ name: String) async throws -> Space {
        var draft = SpaceName(nil, among: m.spaces)
        draft.new = name
        let done = await m.nameAsked(draft, with: m.asking)
        XCTAssertTrue(done)
        return try XCTUnwrap(m.spaces.first { $0.name == name })
    }

    func testAVaultKeepsItsItemsApart() async throws {
        let m = try await filled(), asked = rig.touch.texts.count
        XCTAssertEqual(m.spaces.map(\.name), ["個人"])
        var work = try await space(m, "Work")
        XCTAssertEqual(m.filter, .space(work), "the new one is in view")
        XCTAssertEqual(m.shown, [])
        m.filter = .all
        var draft = SpaceDraft(try item(m, "Alpha"), among: m.spaces)
        draft.new = "Work"
        var done = await m.moveAsked(try item(m, "Alpha"), draft, with: m.asking)
        XCTAssertTrue(done)
        XCTAssertEqual(m.spaces.map(\.name), ["個人", "Work"])
        m.filter = .space(work)
        XCTAssertEqual(m.shown.map(\.title), ["Alpha"])
        try await m.add(.login, login("Delta"), request: UUID())
        XCTAssertEqual(m.shown.map(\.title), ["Alpha", "Delta"], "what is added there belongs there")
        var name = SpaceName(work, among: m.spaces)
        name.new = "Job"
        done = await m.nameAsked(name, with: m.asking)
        XCTAssertTrue(done)
        work = try XCTUnwrap(m.spaces.last)
        XCTAssertEqual([work.name, m.filter.name], ["Job", "Job"])
        XCTAssertEqual(m.shown.map(\.title), ["Alpha", "Delta"])
        await m.setQuiet(work, true)
        XCTAssertEqual(m.quiet, [work.id])
        m.quick.begin()
        XCTAssertEqual(m.quick.found.map(\.title), ["Beta", "Gamma"])
        let suggested = try await m.suggestions()
        XCTAssertFalse(suggested.contains { s in [try? item(m, "Alpha").id, try? item(m, "Delta").id].contains(s.item) })
        await m.setQuiet(work, false)
        XCTAssertEqual(m.quiet, [])
        await m.dropAsked(work, trash: false)
        XCTAssertEqual(m.spaces.map(\.id), [""])
        XCTAssertEqual(m.filter, .all)
        XCTAssertEqual(m.items.map(\.shelf.space), ["", "", "", ""])
        draft = SpaceDraft(try item(m, "Alpha"), among: m.spaces)
        draft.new = "Home"
        done = await m.moveAsked(try item(m, "Alpha"), draft, with: m.asking)
        XCTAssertTrue(done)
        XCTAssertEqual(m.space(of: try item(m, "Alpha"))?.name, "Home", "made on the way")
        await m.dropAsked(try XCTUnwrap(m.spaces.last), trash: true)
        XCTAssertEqual(m.trash.map(\.title), ["Alpha"])
        XCTAssertEqual(rig.touch.texts.count, asked)
    }

    func testWhatIsKeptOfAQuietVaultDoesNotNameIt() {
        var rules = Rules()
        XCTAssertNil(rules.stored["quietSpaces"])
        rules.quiet.set("Work", true)
        let kept = Rules(stored: rules.stored)
        XCTAssertEqual(kept, rules)
        XCTAssertTrue(kept.quiet.contains("Work") && !kept.quiet.contains("Home") && !kept.quiet.contains(""))
        XCTAssertFalse("\(rules.stored)".contains("Work"))
        XCTAssertFalse(rules.quiet.stored.contains { $0.range(of: Data("Work".utf8)) != nil })
        XCTAssertTrue(Rules(stored: ["quietSpaces": [Data([1])]]).quiet.isEmpty)
    }

    func testTheNameOfAVault() throws {
        let home = Space(id: "1", name: "Home")
        var d = SpaceDraft(Item(id: Data(), revision: Data(), kind: .login, title: "t", username: "", sites: [], hasSecret: true, hasNotes: false, hasCode: false, fields: [], passkeys: []), among: [Space(), home])
        XCTAssertEqual([d.result, d.isReady ? "ready" : ""], ["", "ready"])
        d.chosen = "1"
        XCTAssertEqual(d.result, "1")
        d.new = " Work "
        XCTAssertNil(d.result, "it has to be made")
        XCTAssertEqual(d.typed, "Work")
        (d.chosen, d.new) = ("", "Home")
        XCTAssertEqual(d.result, "1", "one that is there is taken by its name")
        for bad in ["a\nb", String(repeating: "a", count: 61)] {
            d.new = bad
            XCTAssertFalse(d.isReady, bad)
        }
        var n = SpaceName(nil, among: [Space(), home])
        XCTAssertFalse(n.isReady)
        n.new = "Home"
        XCTAssertTrue(n.isTaken && !n.isReady)
        n.new = "Work"
        XCTAssertTrue(n.isReady)
        XCTAssertTrue(SpaceName(home, among: [Space(), home]).isReady, "its own name is not taken")
        XCTAssertEqual(Space(id: "2").name, "名前のない保管庫")
    }

    func testAnotherOneLikeItAndTheOrder() async throws {
        let m = try await filled()
        await m.duplicateAsked(try item(m, "Alpha"))
        XCTAssertEqual(m.selected?.title, "Alphaのコピー")
        XCTAssertEqual(m.items.count, 4)
        XCTAssertEqual(m.order, .name)
        let all = m.items
        func dated(_ i: Item, _ seconds: Double?) -> Item {
            var i = i
            i.shelf.created = seconds.map { Date(timeIntervalSince1970: $0) }
            return i
        }
        let some = [dated(all[0], nil), dated(all[1], 10), dated(all[2], 20)]
        XCTAssertEqual(Order.created.sorted(some).map(\.id), [all[2].id, all[1].id, all[0].id], "the latest first, and the unknown last")
    }

    func testFilesGoInAndComeOutAsTheyWere() async throws {
        let m = try await filled(), folder = root.appending(path: "files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (from, to, large) = (folder.appending(path: "証明書.pdf"), folder.appending(path: "to.pdf"), folder.appending(path: "large"))
        let data = Data((0..<1_300_000).map { UInt8($0 % 251) })
        try data.write(to: from)
        m.selection = try item(m, "Alpha").id
        let asked = rig.touch.texts.count, looks = m.refreshed
        await m.addFileAsked(try item(m, "Alpha"), from)
        XCTAssertEqual(rig.touch.texts.count, asked, "what comes in is not asked about")
        XCTAssertGreaterThan(m.refreshed, looks)
        let holder = try item(m, "Alpha")
        let files = try await m.files(holder), file = try XCTUnwrap(files.first)
        XCTAssertEqual(files.map(\.name), ["証明書.pdf"])
        XCTAssertEqual(file.size, data.count)
        XCTAssertTrue(file.whole)
        XCTAssertEqual(m.items.count, 3)

        await m.saveFileAsked(holder, file, to: to)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、example.comの「Alpha」（ユーザー名「me」）のファイルを、暗号化されない形で保管庫の外に保存")
        XCTAssertEqual(try Data(contentsOf: to), data)

        FileManager.default.createFile(atPath: large.path(percentEncoded: false), contents: nil)
        try FileHandle(forWritingTo: large).truncate(atOffset: UInt64(ItemFile.most) + 1)
        await m.addFileAsked(holder, large)
        XCTAssertEqual(m.asking.outcome, .failed(Failure.fileTooLarge.message))

        await m.removeFileAsked(holder, file)
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、example.comの「Alpha」（ユーザー名「me」）のファイルを完全に削除")
        let left = try await m.files(holder)
        XCTAssertEqual(left, [])
    }

    func testAFileGetsANameThatIsOnlyAName() {
        func safe(_ n: String) -> String { ItemFile(id: Data(), name: n, size: 0, whole: true).safeName }
        XCTAssertEqual([safe("a/b:c.pdf"), safe(".."), safe(".zshrc"), safe("x.pdf")], ["a-b-c.pdf", "file..", "file.zshrc", "x.pdf"])
    }

    func testAPasswordThatWasMadeStaysWithoutBeingSaved() async throws {
        let m = try await filled()
        await m.keepMade("made-1", site: "example.com")
        await m.keepMade("made-2", site: "")
        let all = try await m.made()
        XCTAssertEqual(all.map(\.site).sorted(), ["", "example.com"])
        XCTAssertEqual(m.items.count, 3, "it is no item")
        let one = try XCTUnwrap(all.first { !$0.site.isEmpty })
        let text = try await m.reveal(one)
        XCTAssertEqual(text, "made-1")
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「example.com」のパスワードを表示")
        try await m.copy(one)
        XCTAssertEqual(rig.clipboard.text, "made-1")
    }

    func testWeakAndRepeatedPasswordsNeedAttention() async throws {
        let m = try await filled()
        for t in ["One", "Two"] { try await m.add(.login, login(t, secret: "qW8$zRt5&pLm3@", site: "https://\(t.lowercased()).example.com"), request: UUID()) }
        try await m.add(.login, login("Weak", secret: "password1", site: "https://example.com"), request: UUID())
        await m.refreshReviews()
        XCTAssertEqual(m.reviews[try item(m, "One").id], Review(others: 1))
        XCTAssertEqual(m.reviews[try item(m, "Weak").id], Review(isWeak: true))
        XCTAssertNil(m.reviews[try item(m, "Alpha").id])
        m.filter = .attention
        XCTAssertEqual(m.shown.map(\.title), ["One", "Two", "Weak"])
        await m.locked()
        XCTAssertEqual(m.reviews, [:])
        XCTAssertEqual(m.filter, .all)
    }

    /// The vault takes no such site from the window, but an import may bring one.
    func testASiteWithoutEncryptionNeedsAttention() async throws {
        let m = try await opened()
        func imported(_ sites: String..., hasSecret: Bool = true) -> Item {
            Item(id: Data(), revision: Data(), kind: .login, title: "t", username: "me", sites: sites.map { Site(url: $0) }, hasSecret: hasSecret, hasNotes: false, hasCode: false, fields: [], passkeys: [])
        }
        XCTAssertEqual(imported("https://example.com", "http://example.com").openSite?.url, "http://example.com")
        for site in ["https://example.com", "http://localhost:3000", "http://a.localhost", "http://127.0.0.1", "example.com"] {
            XCTAssertNil(imported(site).openSite, site)
        }
        XCTAssertNil(imported("http://example.com", hasSecret: false).openSite, "nothing to lose")
        var i = imported("http://example.com")
        XCTAssertTrue(m.needsAttention(i))
        i.shelf.archived = true
        XCTAssertFalse(m.needsAttention(i))
        // So does a rule that is about to stop working, or has.
        var ruled = imported("https://example.com"), rule = Rule(name: "r", allows: .signGit)
        for (days, needs) in [(20.0, false), (3, true), (-1, true)] {
            rule.until = .now + days * 86400
            ruled.rules = [rule]
            XCTAssertEqual(m.needsAttention(ruled), needs, "\(days)")
        }
    }
}
