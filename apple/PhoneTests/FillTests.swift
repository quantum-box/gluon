import CryptoKit
import GluonCore
import XCTest

@MainActor final class FillTests: PhoneCase {
    private var filled: FillModel.Filled?

    /// As after the app was opened once.
    private func ready() async throws {
        let vault = PhoneVault(home)
        _ = try await vault.look()
        _ = try await vault.bring(try backup(passkeyAt: "example.org"), .password(Self.onMac), newPassword: Self.onPhone)
        try Latch(try await vault.unlock(password: Self.onPhone)).save(home)
        await vault.close()
    }
    private func ask(_ request: FillModel.Ask) async throws -> FillModel {
        let model = FillModel(home)
        filled = nil
        model.start(request) { self.filled = $0 }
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

    func testWithoutAFaceOrAFingerThereIsNothing() async throws {
        try await ready()
        Latch.remove(home)
        let model = try await ask(.fill(.password, .address("https://github.com/login")))
        guard case .stopped(_, canRetry: false) = model.step else { return XCTFail("\(model.step)") }
    }
}
