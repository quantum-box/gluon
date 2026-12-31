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
        XCTAssertEqual(rig.touch.texts.last?.hasSuffix("の前のパスワードを削除"), true)
        XCTAssertEqual(try item(m, "Alpha").shelf.earlier, [])
        XCTAssertTrue(m.revealed.isEmpty)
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
