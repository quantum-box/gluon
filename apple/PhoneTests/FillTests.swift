import CryptoKit
import GluonCore
import XCTest

@MainActor final class FillTests: PhoneCase {
    private var filled: FillModel.Filled?

    /// As after the app was opened once.
    private func ready(_ entries: [Entry] = PhoneCase.usual) async throws {
        let vault = PhoneVault(home)
        _ = try await vault.look()
        _ = try await vault.bring(try backup(entries, passkeyAt: "example.org"), .password(Self.onMac), newPassword: Self.onPhone)
        try Latch(try await vault.unlock(password: Self.onPhone)).save(home)
        await vault.close()
    }
    private func ask(_ request: FillModel.Ask, item: Data? = nil) async throws -> FillModel {
        let model = FillModel(home, nil)
        filled = nil
        model.start(request, item: item) { self.filled = $0 }
        if request.saves {
            guard case .offer = model.step else { return model }
            model.look()
        }
        try await wait("an answer") { model.step != .looking }
        return model
    }
    private func choices(_ m: FillModel) -> [FillModel.Choice] {
        if case .choices(let all) = m.step { all } else { [] }
    }

    func testOnlyWhatFitsThePageIsFilledIn() async throws {
        try await ready()
        let model = try await ask(.fill(.password, .address("https://github.com/login")))
        let all = choices(model)
        XCTAssertEqual(all.count, 1)
        model.fill(try XCTUnwrap(all.first))
        try await wait("the password") { filled != nil }
        guard case .password("hanako@example.com", "dummy-GitHub-1") = filled else { return XCTFail("\(String(describing: filled))") }

        let code = try await ask(.fill(.code, .address("https://github.com/sessions/two-factor")))
        code.fill(try XCTUnwrap(choices(code).first))
        try await wait("the code") { filled != nil }
        guard case .code(let digits) = filled else { return XCTFail("no code") }
        XCTAssertEqual(digits.count, 6)

        for page in ["https://github.com.example.net/login", "http://github.com/login", "https://example.net"] {
            let none = try await ask(.fill(.password, .address(page)))
            XCTAssertEqual(choices(none), [], page)
            none.leave()
        }
        let nowhere = try await ask(.fill(.password, nil))
        guard case .stopped(_, canRetry: false) = nowhere.step else { return XCTFail("a list without a page") }
    }

    func testAPasskeySignsIn() async throws {
        try await ready()
        let hash = Data(SHA256.hash(data: Data("made up".utf8)))
        let model = try await ask(.signIn(.init(site: "example.org", hash: hash, allowed: []), orAt: nil))
        model.fill(try XCTUnwrap(choices(model).first))
        try await wait("the signature") { filled != nil }
        guard case .signedIn(_, let credential, let signed) = filled else { return XCTFail("no signature") }
        XCTAssertFalse(credential.isEmpty)
        XCTAssertEqual(signed.userHandle, Data([7, 7]))
        XCTAssertEqual(signed.authenticatorData.prefix(32), Data(SHA256.hash(data: Data("example.org".utf8))))
        XCTAssertNoThrow(try P256.Signing.ECDSASignature(derRepresentation: signed.signature))

        let other = try await ask(.signIn(.init(site: "example.net", hash: hash, allowed: []), orAt: nil))
        XCTAssertEqual(choices(other), [])
        other.leave()
    }

    /// iOS gives back what it was told, and the vault still decides.
    func testANameFromAboveTheKeyboardLeadsToItsItem() async throws {
        try await ready(Self.usual + [Entry(title: "GitHub at work", user: "work@example.com", secret: "dummy-work-5", site: "https://github.com")])
        let vault = PhoneVault(home)
        _ = try await vault.look()
        _ = try await vault.unlock(password: Self.onPhone)
        let all = try await vault.suggestions()
        await vault.close()
        XCTAssertEqual(Set(all.filter { $0.kind == .password }.map(\.site)), ["https://github.com", "https://bank.example.com"])
        XCTAssertEqual(all.filter { $0.kind == .code }.map(\.user), ["hanako@example.com"])
        let work = try XCTUnwrap(all.first { $0.user == "work@example.com" })
        XCTAssertEqual(PhoneNames.identity(work).recordIdentifier, Record(work.item).text)

        let model = try await ask(.fill(.password, .address(work.site)), item: work.item)
        XCTAssertEqual(choices(model).map(\.item), [work.item])
        XCTAssertEqual(model.suggestedFor, "github.com")
        model.fill(try XCTUnwrap(choices(model).first))
        try await wait("the password") { filled != nil }
        guard case .password("work@example.com", "dummy-work-5") = filled else { return XCTFail("\(String(describing: filled))") }

        // An item that no longer fits is not given out for its name.
        let bank = try await ask(.fill(.password, .address("https://bank.example.com")), item: work.item)
        XCTAssertFalse(choices(bank).map(\.item).contains(work.item))
        bank.leave()

        let key = try XCTUnwrap(all.first { $0.site == "example.org" })
        guard case .passkey(let credential, let handle) = key.kind else { return XCTFail("\(key)") }
        XCTAssertEqual(handle, Data([7, 7]))
        filled = nil
        let signing = FillModel(home, nil)
        signing.start(.signIn(.init(site: "example.org", hash: Data(SHA256.hash(data: Data("made up".utf8))), allowed: [credential]), orAt: nil), item: key.item) { self.filled = $0 }
        try await wait("the signature, without another choice") { filled != nil }
        guard case .signedIn = filled else { return XCTFail("no signature") }
    }

    /// The next backup from the Mac would undo it.
    func testNothingIsSavedIntoACopy() async throws {
        try await ready()
        let typed = FillModel.Typed(page: .address("https://github.com/login"), name: "github.com", user: "hanako@example.com", password: "dummy-other", visit: "1")
        let key = PhoneVault.NewPasskey(site: "example.org", userName: "hanako", userHandle: Data([8]), excluded: [], algorithms: [-7])
        for request in [FillModel.Ask.save(typed), .create(key)] {
            let model = try await ask(request)
            guard case .stopped(_, canRetry: false) = model.step else { return XCTFail("\(model.step)") }
            XCTAssertNil(filled)
            model.leave()
        }
        XCTAssertFalse(FillModel.isSaved(typed))
        // Nobody is asked for a face in vain.
        let model = FillModel(home, nil)
        model.start(.create(.init(site: "example.org", userName: "hanako", userHandle: Data([8]), excluded: [], algorithms: [-257]))) { _ in }
        guard case .stopped(_, canRetry: false) = model.step else { return XCTFail("\(model.step)") }
    }

    func testOnlyCardsAndAddressesGoIntoAnyField() async throws {
        try await ready(Self.usual + [Entry(kind: .card, title: "Travel", user: "HANAKO TEST", secret: "4111 1111 1111 1111")])
        let model = try await ask(.insert)
        guard case .cards(let all) = model.step else { return XCTFail("\(model.step)") }
        XCTAssertEqual(all.map(\.name), ["Travel"])
        model.open(all[0])
        guard case .pieces(_, let pieces) = model.step else { return XCTFail("\(model.step)") }
        XCTAssertEqual(pieces.map(\.part), [.secret, nil])
        model.insert(pieces[0])
        try await wait("the number") { filled != nil }
        guard case .text("4111111111111111") = filled else { return XCTFail("\(String(describing: filled))") }
    }

    func testAMadePasswordKeepsToTheRulesOfTheSite() {
        for (rules, length) in [
            ("", 20),
            ("minlength: 8; maxlength: 12; required: lower; required: upper; required: digit; allowed: [-_];", 12),
            ("minlength: 30; something else; required: nonsense", 30),
            ("maxlength: 4; required: digit", 4),
            ("required: lower; max-consecutive: 1; allowed: digit, [;]];", 20),
        ] {
            let r = PasswordRules(rules)
            for _ in 0..<50 {
                let p = r.password()
                XCTAssertEqual(p.count, length, rules)
                XCTAssertTrue(r.allows(p), "\(rules): \(p)")
            }
        }
        XCTAssertTrue(PasswordRules("maxlength: 4; required: digit").password().allSatisfy(\.isNumber))
        XCTAssertNil(PasswordRules("required: special").password(symbols: false))
        XCTAssertFalse(PasswordRules("maxlength: 20").allows("one-two-three-four-five-six"))
        XCTAssertTrue(PasswordRules("").allows("one-two-three-four-five-six"))
        XCTAssertEqual(PasswordRules("required: lower; required: [!]").password(symbols: false), nil)
    }

    func testWithoutAFaceOrAFingerThereIsNothing() async throws {
        try await ready()
        Latch.remove(home)
        let model = try await ask(.fill(.password, .address("https://github.com/login")))
        guard case .stopped(_, canRetry: false) = model.step else { return XCTFail("\(model.step)") }
    }
}
