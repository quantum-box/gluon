@testable import GluonAgentCore
@testable import GluonCore
import XCTest

/// Answers as Have I Been Pwned does, from memory, and remembers what it was asked.
private actor FakeLeaks: LeakAsking {
    struct Down: Error {}
    private(set) var asked: [String] = []
    private var down = false
    func set(down: Bool) { self.down = down }
    func answer(_ prefix: String) async throws -> String {
        asked.append(prefix)
        if down { throw Down() }
        // The rest of the SHA-1 of "password", and one that is only padding.
        return "0018A45C4D1DEF81644B54AB7F969B88D65:0\r\n" + (prefix == "5BAA6" ? "1E4C9B93F3F0682250B6CF8331B7EE68FD8:9545824\r\n" : "")
    }
}

@MainActor final class LeakTests: RigCase {
    private func opened(_ leaks: Leaks, _ store: UserDefaults) async throws -> AppModel {
        rig = Rig(root, leaks: leaks)
        let m = AppModel(rig.transport(), store: store)
        m.readingTime = .zero
        await m.start()
        try await m.create(password: password)
        for (title, secret) in [("Leaked", "password"), ("Same", "password"), ("Fine", "qW8$zRt5&pLm3@")] {
            var d = Draft()
            (d.title, d.secret) = (title, secret)
            try await m.add(.login, d.patch, request: UUID())
        }
        return m
    }

    func testNothingIsAskedUntilTheOwnerWantsIt() async throws {
        let name = UUID().uuidString, store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let service = FakeLeaks()
        let m = try await opened(Leaks(service), store)
        await m.refreshReviews()
        var asked = await service.asked
        XCTAssertEqual(asked, [])
        XCTAssertFalse(m.findsLeaks)

        m.findsLeaks = true
        await m.refreshReviews()
        asked = await service.asked
        XCTAssertEqual(asked.count, 2, "once for each password, not for each item")
        XCTAssertTrue(asked.contains("5BAA6"))
        XCTAssertTrue(asked.allSatisfy { $0.count == 5 })
        func leaked() -> [String] { m.items.filter { m.reviews[$0.id]?.isLeaked == true }.map(\.title) }
        XCTAssertEqual(leaked(), ["Leaked", "Same"])
        m.filter = .attention
        XCTAssertEqual(m.shown.map(\.title), ["Leaked", "Same"])

        // Not again today, and after a change only about that one.
        await m.refreshReviews()
        asked = await service.asked
        XCTAssertEqual(asked.count, 2)
        m.findsLeaks = false
        XCTAssertEqual(leaked(), [])
        await m.refreshReviews()
        XCTAssertEqual(leaked(), [])
        XCTAssertTrue(AppModel(rig.transport(), store: store).findsLeaks == false)
    }

    func testWithoutAConnectionNothingIsSaid() async throws {
        let name = UUID().uuidString, store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let service = FakeLeaks()
        await service.set(down: true)
        let m = try await opened(Leaks(service), store)
        m.findsLeaks = true
        do {
            try await m.findLeaks()
            XCTFail("nobody answered")
        } catch { XCTAssertEqual(error as? Failure, .leaksUnreachable) }
        await service.set(down: false)
        let n = try await m.findLeaks()
        XCTAssertEqual(n, 2)
    }
}
