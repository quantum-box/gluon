import AppKit
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// The search from any app, with the real vault behind it.
@MainActor final class QuickTests: RigCase {
    private var time = Date()
    private func filled() async throws -> AppModel {
        let m = AppModel(newRig().transport(), now: { [unowned self] in time })
        await m.start()
        try await m.create(password: password)
        for t in ["Alpha", "Beta", "Gamma"] { try await m.add(.login, login(t, secret: "secret of \(t)", site: "https://example.com"), request: UUID()) }
        var d = Draft()
        (d.title, d.secret, d.oneTimeCode) = ("Delta", "secret of Delta", "JBSWY3DPEHPK3PXP")
        try await m.add(.login, d.patch, request: UUID())
        return m
    }

    func testItLeavesTheWindowAlone() async throws {
        let m = try await filled(), q = m.quick
        m.search = "beta"
        let there = m.selection
        q.begin()
        XCTAssertEqual(q.found.map(\.title), ["Alpha", "Beta", "Delta", "Gamma"])
        q.search = "gam"
        XCTAssertEqual(q.selected?.title, "Gamma")
        let done = await q.copy(.secret)
        XCTAssertTrue(done)
        XCTAssertEqual(rig.clipboard.text, "secret of Gamma")
        XCTAssertEqual(m.search, "beta")
        XCTAssertEqual(m.selection, there)
        XCTAssertEqual(m.asking.outcome, .none)
        q.begin()
        XCTAssertEqual(q.found.map(\.title), ["Gamma", "Alpha", "Beta", "Delta"], "what was used last comes first")
    }

    func testTheCodeComesAfterThePassword() async throws {
        let m = try await filled(), q = m.quick
        q.begin()
        q.search = "delta"
        XCTAssertEqual(q.main, .copy(.secret))
        _ = await q.copy(.secret)
        q.begin()
        XCTAssertEqual(q.selected?.title, "Delta")
        XCTAssertEqual(q.main, .copyCode)
        let done = await q.copyCode()
        XCTAssertTrue(done)
        XCTAssertEqual(rig.clipboard.text?.count, 6)
        q.begin()
        XCTAssertEqual(q.main, .copy(.secret), "it was used")
        _ = await q.copy(.secret)
        time += 61
        q.begin()
        XCTAssertEqual(q.main, .copy(.secret), "too late")
    }

    func testANoCopiesNothingAndALockForgetsEverything() async throws {
        let m = try await filled(), q = m.quick
        q.begin()
        rig.touch.owner = .no
        let done = await q.copy(.secret)
        XCTAssertFalse(done)
        XCTAssertNil(rig.clipboard.text)
        XCTAssertEqual(q.asking.outcome, .refused("取り消しました。何もコピーしていません"))
        q.search = "a"
        await m.locked()
        XCTAssertEqual(q.search, "")
        XCTAssertEqual(q.found, [])
        XCTAssertNil(q.selected)
        XCTAssertNil(q.main)
        let after = await q.copy(.secret)
        XCTAssertFalse(after)
    }

    func testTheKeysAreThoseOfTheMenu() async throws {
        let m = try await filled()
        var closed = 0, put: [String] = []
        let before = Clip.put
        Clip.put = { put.append($0) }
        defer { Clip.put = before }
        let acts = QuickActs(model: m, close: { closed += 1 })
        func press(_ key: String, _ flags: NSEvent.ModifierFlags) -> Bool {
            acts.press(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!)
        }
        m.quick.begin()
        XCTAssertTrue(press("U", [.command, .shift]))
        XCTAssertEqual(put, ["me"])
        XCTAssertEqual(closed, 1)
        XCTAssertTrue(press("C", [.command, .shift]))
        await eventually { closed == 2 }
        XCTAssertEqual(rig.clipboard.text, "secret of Alpha")
        XCTAssertFalse(press("v", .command), "pasting into the search still works")
        XCTAssertTrue(press("l", .command))
        await eventually { m.phase == .locked }
        XCTAssertFalse(press("U", [.command, .shift]))
        XCTAssertEqual(put.count, 1)
    }
}
