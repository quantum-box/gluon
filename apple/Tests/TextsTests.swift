import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// What the programs say, and in which language. That no text is missing is checked in texts.test.mjs.
final class TextsTests: XCTestCase {
    private func inEnglish<T>(_ act: () throws -> T) rethrows -> T { try Texts.$other.withValue(Texts("en"), operation: act) }
    private func made(_ language: String, _ strings: String) -> Texts { Texts(language, Data(#"{"strings": {\#(strings)}}"#.utf8)) }

    func testTheTextsAreInTheProgram() {
        XCTAssertEqual(Texts.mine.language, "ja", "the scheme decides it, or every other test would depend on this Mac")
        for l in Texts.languages { XCTAssertFalse(Texts(l).isEmpty, l) }
        XCTAssertEqual(L("Cancel"), "やめる")
        XCTAssertEqual(inEnglish { L("Cancel") }, "Cancel")
    }

    func testOneAndMany() {
        XCTAssertEqual([0, 1, 2].map { n in L("\(n) passkeys") }, ["パスキー0件", "パスキー1件", "パスキー2件"])
        XCTAssertEqual(inEnglish { [0, 1, 2].map { n in L("\(n) passkeys") } }, ["0 passkeys", "1 passkey", "2 passkeys"])
    }

    /// A name comes from anybody, and must never decide what a text says around it.
    func testANameIsNeverReadAsAText() {
        let odd = #"%@ %1$@ %% %2$@ \(x)"#
        XCTAssertEqual(L("Copy \(odd)"), "\(odd)をコピー")
        XCTAssertEqual(inEnglish { L("Copy \(odd)") }, "Copy \(odd)")
        let turned = made("ja", #""%@ of %@ 100%%": {"localizations": {"ja": {"stringUnit": {"value": "100%% %2$@の%1$@"}}}}"#)
        Texts.$other.withValue(turned) {
            XCTAssertEqual(L("\(odd) of \("b") 100%"), "100% bの\(odd)")
            XCTAssertEqual(L("not there \(odd) 5%"), "not there \(odd) 5%", "a missing text is shown in English")
        }
    }

    func testSentencesStandApartAsInTheLanguage() {
        XCTAssertEqual(sentences("一。", "", "二。"), "一。二。")
        XCTAssertEqual(["a", "b"].listed, "a、b")
        XCTAssertEqual("一".ended, "一。")
        XCTAssertEqual("一。".ended, "一。")
        inEnglish {
            XCTAssertEqual(sentences("One.", "", "Two."), "One. Two.")
            XCTAssertEqual(["a", "b"].listed, "a, b")
            XCTAssertEqual("One".ended, "One.")
            XCTAssertEqual("One.".ended, "One.")
        }
    }

    /// macOS puts them after "Gluon is trying to". The owner decides by these words alone.
    func testTheQuestionsInEnglish() throws {
        func item(_ title: String, _ user: String = "", _ sites: [Site] = []) -> Item {
            Item(id: Data(), revision: Data(), kind: .login, title: title, username: user, sites: sites, hasSecret: true, hasNotes: false,
                 hasCode: false, fields: [], passkeys: [], damaged: false)
        }
        try inEnglish {
            XCTAssertEqual(PromptText.delete(item("T")), "delete “T”, asked for in Gluon’s window")
            XCTAssertEqual(PromptText.delete(item("x” and copy “y")), "delete “x’ and copy ‘y”, asked for in Gluon’s window")
            XCTAssertEqual(
                try PromptText.reveal(item("T", "me", [Site(url: "https://example.com"), Site(url: "https://other.test")]), 1, 0),
                "show the password of “T” (user name “me”) at example.com (and 1 more), asked for in Gluon’s window")
            XCTAssertEqual(PromptText.commitImport(1), "bring in 1 item from an exported file, asked for in Gluon’s window")
            XCTAssertEqual(PromptText.commitImport(12), "bring in 12 items from an exported file, asked for in Gluon’s window")
        }
    }
}
