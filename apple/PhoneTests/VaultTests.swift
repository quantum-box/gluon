import CryptoKit
import GluonCore
import UIKit
import XCTest

final class VaultTests: PhoneCase {
    func testABackupFromTheMacOpensHere() async throws {
        let file = try backup()
        let vault = PhoneVault(home)
        let first = try await vault.look()
        XCTAssertEqual(first, .nothingYet)
        await refused(.unlockFailed) { _ = try await vault.bring(file, .password("not this one, surely"), newPassword: Self.onPhone) }
        await refused(.weakPassword) { _ = try await vault.bring(file, .password(Self.onMac), newPassword: "short") }
        let count = try await vault.bring(file, .password(Self.onMac), newPassword: Self.onPhone)
        XCTAssertEqual(count, 4)
        await refused(.unlockFailed) { _ = try await vault.unlock(password: Self.onMac) }
        _ = try await vault.unlock(password: Self.onPhone)

        let items = try await vault.items()
        XCTAssertEqual(Set(items.map(\.name)), ["GitHub", "Example Bank", "Deploy Token", "Wi-Fi"])
        let one = try XCTUnwrap(items.first { $0.name == "GitHub" })
        let (secret, notes, code) = (try await vault.reveal(one.id, .secret), try await vault.reveal(one.id, .notes), try await vault.code(one.id, at: Self.now))
        XCTAssertEqual(secret, "dummy-GitHub-1")
        XCTAssertEqual(notes, "a made-up note")
        XCTAssertEqual(code.code.count, 6)
        XCTAssertEqual(code.left, 30)
        await vault.close()
        await refused(.sessionExpired) { _ = try await vault.items() }
    }

    @MainActor func testItemsAreKeptAsOnTheMac() async throws {
        var (work, old) = (Shelf(), Shelf())
        (work.favorite, work.tags, old.archived) = (true, ["Work"], true)
        var gone = Shelf()
        gone.trashed = .now
        var entries = Self.usual
        entries[0].shelf = work
        entries += [
            Entry(title: "Old GitHub", secret: "dummy-old-5", site: "https://github.com", shelf: old),
            Entry(title: "Deleted GitHub", secret: "dummy-gone-6", site: "https://github.com", shelf: gone),
            Entry(title: "Shop", secret: "dummy-Bank-2", site: "https://shop.example.com"),
        ]
        let model = VaultModel(home)
        await model.appear()
        model.choose(try backup(entries))
        await model.bring(try XCTUnwrap(model.backup), password: Self.onMac, new: Self.onMac)
        func names(_ f: Filter) -> [String] {
            model.filter = f
            return model.items.filter(model.isListed).map(\.name)
        }
        XCTAssertEqual(names(.all), ["Deploy Token", "Example Bank", "GitHub", "Shop", "Wi-Fi"])
        XCTAssertEqual(names(.favorites), ["GitHub"])
        XCTAssertEqual(names(.tag("Work")), ["GitHub"])
        XCTAssertEqual(names(.kind(.token)), ["Deploy Token"])
        XCTAssertEqual(names(.archive), ["Old GitHub"])
        XCTAssertEqual(names(.trash), ["Deleted GitHub"])
        try await wait("the advice") { !model.reviews.isEmpty }
        XCTAssertTrue(Set(names(.attention)).isSuperset(of: ["Example Bank", "Shop"]), "the same password twice")
        XCTAssertFalse(names(.attention).contains("Old GitHub"))
        XCTAssertEqual(model.reviews[try XCTUnwrap(model.items.first { $0.name == "Shop" }).id]?.others, 1)

        // Without sync it is a copy to read.
        let github = try XCTUnwrap(model.items.first { $0.name == "GitHub" })
        await model.arrange(github) { $0.favorite = false }
        XCTAssertEqual(names(.favorites), ["GitHub"])
        model.lock()
        await model.closing?.value

        XCTAssertEqual(model.order, .name)
        // Filled in nowhere.
        let vault = PhoneVault(home)
        _ = try await vault.look()
        _ = try await vault.unlock(password: Self.onMac)
        let fits = try await vault.logins(.password, .address("https://github.com/login"))
        XCTAssertEqual(fits.map(\.title), ["GitHub"])
        await vault.close()
    }

    private actor FakeNames: NameStore {
        private(set) var there: [Suggestion] = []
        func isEnabled() -> Bool { true }
        func replace(with all: [Suggestion]) { there = all }
        func removeAll() { there = [] }
    }

    @MainActor func testIOSKnowsNamesOnlyAsLongAsTheOwnerWants() async throws {
        defer { UserDefaults.standard.removeObject(forKey: "suggestNames") }
        UserDefaults.standard.removeObject(forKey: "suggestNames")
        var old = Shelf()
        old.archived = true
        let names = FakeNames()
        let model = VaultModel(home, names: names)
        await model.appear()
        model.choose(try backup(Self.usual + [Entry(title: "Old", user: "old", secret: "dummy-old-5", site: "https://old.example.com", shelf: old)]))
        await model.bring(try XCTUnwrap(model.backup), password: Self.onMac, new: Self.onMac)
        await model.naming?.value
        var there = await names.there
        XCTAssertEqual(Set(there.map(\.site)), ["https://github.com", "https://bank.example.com"])

        // Still there while it is locked, and gone at once if the owner says so.
        await model.lockHere()
        await model.naming?.value
        there = await names.there
        XCTAssertFalse(there.isEmpty)
        model.suggestsNames = false
        await model.naming?.value
        there = await names.there
        XCTAssertEqual(there, [])
        await model.unlock(password: Self.onMac)
        await model.naming?.value
        there = await names.there
        XCTAssertEqual(there, [])
        model.suggestsNames = true
        await model.naming?.value
        there = await names.there
        XCTAssertFalse(there.isEmpty)
        await model.remove()
        await model.naming?.value
        there = await names.there
        XCTAssertEqual(there, [])
    }

    @MainActor func testSettingsStayWithinTheirLimits() {
        defer { for k in ["idleMinutes", "clearsAfter"] { UserDefaults.standard.removeObject(forKey: k) } }
        UserDefaults.standard.set(600, forKey: "idleMinutes")
        UserDefaults.standard.set(0, forKey: "clearsAfter")
        let model = VaultModel(home)
        XCTAssertEqual(model.idleMinutes, 10)
        XCTAssertEqual(model.clearsAfter, 60)
        (model.idleMinutes, model.clearsAfter) = (1, 30)
        let next = VaultModel(home)
        XCTAssertEqual([next.idleMinutes, next.clearsAfter], [1, 30])
        XCTAssertEqual(GeneratorPage.pin(6).filter(\.isNumber).count, 6)
    }

    func testWhatIsKeptOpensItInAnotherProgram() async throws {
        let first = PhoneVault(home)
        _ = try await first.look()
        _ = try await first.bring(try backup(), .password(Self.onMac), newPassword: Self.onPhone)
        try Latch(try await first.unlock(password: Self.onPhone)).save(home)
        await first.close()

        let (next, latch) = (PhoneVault(home), try XCTUnwrap(Latch.load(home)))
        let now = try await next.look()
        XCTAssertEqual(now, .ready)
        try await next.unlock(try await latch.open("test"))
        let items = try await next.items()
        XCTAssertEqual(items.count, 4)

        // A file goes in and comes out as it was.
        let places = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: places, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: places) }
        let (from, to) = (places.appending(path: "from"), places.appending(path: "to"))
        try Data((0..<700_000).map { UInt8($0 % 251) }).write(to: from)
        try await next.add(from, name: "scan.pdf", to: items[0], request: UUID())
        let found = try await next.items().first { $0.id == items[0].id }
        let holder = try XCTUnwrap(found)
        let files = try await next.files(holder), file = try XCTUnwrap(files.first)
        XCTAssertEqual(files.map(\.name), ["scan.pdf"])
        try await next.save(file, of: holder, to: to)
        XCTAssertEqual(try Data(contentsOf: from), try Data(contentsOf: to))
        try await next.remove(file, of: holder)
        let none = try await next.files(holder)
        XCTAssertEqual(none, [])

        // A newer backup replaces everything, also what opened the vault before.
        let old = try await latch.open("test")
        _ = try await next.bring(try backup([Entry(title: "Only one", secret: "dummy-5")]), .password(Self.onMac), newPassword: Self.onPhone)
        await refused(.unlockFailed) { try await next.unlock(old) }
        _ = try await next.unlock(password: Self.onPhone)
        let after = try await next.items()
        XCTAssertEqual(after.map(\.name), ["Only one"])
        let left = try FileManager.default.contentsOfDirectory(at: home.folder.appending(path: "vaults"), includingPropertiesForKeys: nil)
        XCTAssertEqual(left.count, 1, "the older copy is still there")
        await next.close()
    }

    func testTheWayInEnds() throws {
        let kept = PhoneVault.Kept(secret: Data(repeating: 1, count: 32), box: Data([2]))
        let latch = try Latch(kept, now: Self.now)
        XCTAssertFalse(latch.isOver(now: Self.now + Latch.life - 1))
        XCTAssertTrue(latch.isOver(now: Self.now + Latch.life + 1))
        XCTAssertTrue(latch.isOver(now: Self.now - 1), "the clock was turned back")

        try Latch(kept).save(home)
        for _ in 1..<Latch.failuresAllowed { try XCTUnwrap(Latch.load(home)).countFailure(home) }
        try XCTUnwrap(Latch.load(home)).countFailure(home)
        XCTAssertNil(Latch.load(home))
    }

    @MainActor func testTheScreensFollowTheVault() async throws {
        let model = VaultModel(home)
        await model.appear()
        XCTAssertEqual(model.step, .empty)
        model.choose(try backup())
        let b = try XCTUnwrap(model.backup)
        await model.bring(b, password: "not this one, surely", new: "not this one, surely")
        XCTAssertEqual(model.step, .empty)
        XCTAssertNotNil(model.problem)
        XCTAssertNotNil(model.backup)
        await model.bring(b, password: Self.onMac, new: Self.onMac)
        XCTAssertEqual(model.step, .open)
        XCTAssertNil(model.problem)
        XCTAssertNil(model.backup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.file.path(percentEncoded: false)), "a copy of the backup was left")
        XCTAssertEqual(model.items.map(\.name), ["Deploy Token", "Example Bank", "GitHub", "Wi-Fi"])

        let one = model.items[2]
        let code = await model.code(one)
        XCTAssertEqual(code?.text.count, 6)
        await model.copy(one, .secret)
        XCTAssertNotNil(model.note)

        // The app goes away and comes back.
        model.lock()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.step, .looking)
        await model.appear()
        XCTAssertEqual(model.step, .open, "a face or a finger opens it")
        XCTAssertEqual(model.items.count, 4)
        let still = await model.reveal(model.items[2], .secret)
        XCTAssertEqual(still, "dummy-GitHub-1", "the closing came after the opening")

        // The button. Then it waits for the owner.
        await model.lockHere()
        await model.appear()
        XCTAssertEqual(model.step, .locked)
        await model.unlock(password: "not this one, surely")
        XCTAssertEqual(model.step, .locked)
        XCTAssertNotNil(model.problem)
        await model.unlock(password: Self.onMac)
        XCTAssertEqual(model.step, .open)

        await model.remove()
        XCTAssertEqual(model.step, .empty)
        XCTAssertFalse(model.hasLatch)
        XCTAssertNil(Latch.load(home))
    }

    private func refused(_ why: Failure, _ act: () async throws -> Void, line: UInt = #line) async {
        do {
            try await act()
            XCTFail("was not refused", line: line)
        } catch { XCTAssertEqual(error as? Failure, why, line: line) }
    }
}
