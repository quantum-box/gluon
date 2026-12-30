import SwiftUI
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// The day on which macOS stops starting the app, and that the owner hears of it in time.
@MainActor final class RunoutTests: ScreenCase {
    private func says(_ text: String, _ w: NSWindow) -> Bool { spoken(w.contentView).contains { $0.text.contains(text) } }
    private func after(days: Double) -> Runout { Runout(.now + days * 86400) }

    /// A profile is a list that somebody signed. Here a key signs that is made for it.
    func testTheEarliestProfileCounts() throws {
        let app = root.appending(path: "Gluon.app"), inside = app.appending(path: "Contents/Helpers/GluonAgent.app/Contents")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        XCTAssertNil(Runout(of: app), "a build without an Apple account")
        XCTAssertNil(Runout(of: root.appending(path: "nowhere")))
        func openssl(_ arguments: String) throws {
            let p = Process()
            (p.executableURL, p.arguments, p.currentDirectoryURL) = (URL(filePath: "/usr/bin/openssl"), arguments.components(separatedBy: " "), root)
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, arguments)
        }
        func profile(_ day: Date, in folder: URL) throws {
            let list = try PropertyListSerialization.data(fromPropertyList: ["ExpirationDate": day, "Name": "Dummy"] as [String: Any], format: .xml, options: 0)
            try list.write(to: root.appending(path: "list"))
            try openssl("smime -sign -nodetach -binary -outform der -signer cert -inkey key -in list -out signed")
            let place = folder.appending(path: "embedded.provisionprofile")
            try? FileManager.default.removeItem(at: place)
            try FileManager.default.moveItem(at: root.appending(path: "signed"), to: place)
        }
        try openssl("req -x509 -newkey rsa:2048 -nodes -subj /CN=test -keyout key -out cert")
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        try profile(day, in: app.appending(path: "Contents"))
        XCTAssertEqual(Runout(of: app), Runout(day))
        try profile(day - 86400, in: inside)
        XCTAssertEqual(Runout(of: app), Runout(day - 86400), "the window is of no use without its agent")
        try Data("no profile".utf8).write(to: inside.appending(path: "embedded.provisionprofile"))
        XCTAssertEqual(Runout(of: app), Runout(day))
    }

    func testItIsNearFromThirtyDaysBefore() {
        let day = Date(timeIntervalSince1970: 1_800_000_000), r = Runout(day)
        XCTAssertFalse(r.isNear(day - 30 * 86400 - 1))
        XCTAssertTrue(r.isNear(day - 30 * 86400))
        XCTAssertFalse(r.isOver(day - 1))
        XCTAssertTrue(r.isOver(day))
        XCTAssertTrue(r.isNear(day + 86400), "still told when it is too late")
    }

    func testTheWindowWarnsOnAnyScreenUntilClosed() async throws {
        let m = try await opened(), setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        var w = try await show(RootView(model: m, setup: setup, runout: after(days: 31)))
        XCTAssertFalse(says("Gluonを開けなくなります", w))
        w = try await show(RootView(model: m, setup: setup, runout: after(days: 29)))
        XCTAssertTrue(says("Gluonを開けなくなります", w))
        await m.locked()
        try await settle()
        XCTAssertTrue(says("Gluonを開けなくなります", w))
        press("閉じる", in: w)
        await eventually { !says("Gluonを開けなくなります", w) }
        w = try await show(RootView(model: m, setup: setup, runout: after(days: -1)))
        XCTAssertTrue(says("期限が切れました", w))
    }

    private final class MadeUpUpdates: Updates {
        var (automatic, checks) = (false, 0)
        func set(automatic: Bool) { self.automatic = automatic }
        func look() {}
        func check() { checks += 1 }
    }
    func testTheSettingsOfferNewVersionsOnlyWhereThereAreAny() async throws {
        let m = try await opened(), setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        var w = try await show(SettingsPage { GeneralSettings(model: m, setup: setup) })
        XCTAssertFalse(says("GitHub", w))
        let updates = MadeUpUpdates()
        w = try await show(SettingsPage(height: 600) { GeneralSettings(model: m, setup: setup, updates: updates) })
        XCTAssertTrue(says("GitHub", w))
        press("アップデートを確認…", in: w)
        await eventually { updates.checks == 1 }
    }

    func testTheSettingsTellTheDay() async throws {
        let m = try await opened(), setup = AgentSetup(AlwaysThere(), signed: true, placed: true, greet: {})
        await setup.look()
        let far = after(days: 200)
        var w = try await show(SettingsPage { GeneralSettings(model: m, setup: setup, runout: far) })
        XCTAssertTrue(says(StoppedPage.day(far.day), w))
        XCTAssertFalse(says("その前に入れ直してください", w))
        w = try await show(SettingsPage { GeneralSettings(model: m, setup: setup, runout: after(days: 10)) })
        XCTAssertTrue(says("その前に入れ直してください", w))
        w = try await show(SettingsPage { GeneralSettings(model: m, setup: setup) })
        XCTAssertFalse(says("署名の期限", w), "nothing is claimed that is not known")
    }
}
