import GluonCore
import SwiftUI
import XCTest

/// Draws the screens into files, only if asked: `TEST_RUNNER_GLUON_PICTURES=<folder> apple/phone.sh test`
@MainActor final class Pictures: PhoneCase {
    func testScreens() async throws {
        guard let path = ProcessInfo.processInfo.environment["GLUON_PICTURES"], !path.isEmpty else { throw XCTSkip("draws only when asked") }
        let folder = URL(filePath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)

        func shot(_ name: String, dark: Bool = false, _ view: some View) async throws {
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = UIHostingController(rootView: view.environment(\.scenePhase, .active))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .seconds(1.5))
            let picture = UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            try picture.write(to: folder.appending(path: name + ".png"))
            window.isHidden = true
        }

        let (vault, phone) = (VaultModel(home), PhoneModel())
        try await shot("1-empty", RootView(vault: vault, phone: phone))
        var entries = Self.usual
        (entries[0].shelf.favorite, entries[0].shelf.tags) = (true, ["Work", "Shared"])
        entries.append(Entry(title: "Example Shop", user: "hanako", secret: "dummy-Bank-2", site: "https://shop.example.com"))
        vault.choose(try backup(entries))
        let b = try XCTUnwrap(vault.backup)
        try await shot("2-bring", BringView(model: vault, backup: b).tint(Color.mark))
        await vault.bring(b, password: Self.onMac, new: Self.onMac)
        try await shot("3-items", RootView(vault: vault, phone: phone))
        try await shot("3-items-dark", dark: true, RootView(vault: vault, phone: phone))
        let one = try XCTUnwrap(vault.items.first { $0.name == "GitHub" })
        try await shot("4-item", NavigationStack { ItemPage(model: vault, item: one) }.tint(Color.mark))
        try await shot("4-item-dark", dark: true, NavigationStack { ItemPage(model: vault, item: one) }.tint(Color.mark))
        try await wait("the advice") { !vault.reviews.isEmpty }
        let shop = try XCTUnwrap(vault.items.first { $0.name == "Example Shop" })
        try await shot("4-advice", NavigationStack { ItemPage(model: vault, item: shop) }.tint(Color.mark))
        try await shot("4-check", NavigationStack { CheckPage(model: vault) }.tint(Color.mark))
        try await shot("4-codes", RootView(vault: vault, phone: phone, part: .codes))
        try await shot("4-generator", RootView(vault: vault, phone: phone, part: .generator))
        try await shot("4-settings", RootView(vault: vault, phone: phone, part: .settings))
        try await shot("4-settings-dark", dark: true, RootView(vault: vault, phone: phone, part: .settings))
        try await shot("4-large", LargePage(large: Large(name: "Password", text: "kT9_vLq2-xWzRmA4pNcd")).tint(Color.mark))
        try await shot("4-made", MadePage(model: vault).tint(Color.mark))
        try await shot("4-new-vault", SpaceNamePage(model: vault, space: nil).tint(Color.mark))
        try await shot("4-move", SpacePage(model: vault, item: one).tint(Color.mark))
        try await shot("4-tags", TagPage(model: vault, item: one).tint(Color.mark))
        await vault.lockHere()
        try await shot("5-locked", VaultView(model: vault).tint(Color.mark))

        // As when the owner goes to Safari.
        vault.lock()
        await vault.closing?.value
        let fill = FillModel(home, nil)
        fill.start(.fill(.password, .address("https://github.com/login"))) { _ in }
        try await wait("the choices") { fill.step != .looking }
        guard case .choices = fill.step else { return XCTFail("\(fill.step)") }
        try await shot("6-fill", FillView(model: fill) {})
        fill.leave()
        let typed = FillModel.Typed(page: .address("https://shop.example.com/join"), name: "shop.example.com", user: "hanako@example.com", password: "dummy-typed", visit: "1")
        fill.start(.save(typed)) { _ in }
        try await shot("6-save", FillView(model: fill) {})
        // This one only has a copy from the Mac.
        fill.look()
        try await wait("the answer") { fill.step != .looking }
        try await shot("6-save-not", FillView(model: fill) {})
        fill.leave()
        fill.start(.create(.init(site: "example.org", userName: "hanako@example.com", userHandle: Data([7]), excluded: [], algorithms: [-7]))) { _ in }
        try await shot("6-passkey", dark: true, FillView(model: fill) {})
        fill.leave()

        let sync = PhoneSync(Syncer(FakeServer(), FakePost()))
        let other = VaultModel(Home(folder: place(), group: ""), sync: sync)
        await other.appear()
        try await shot("8-empty-with-sync", RootView(vault: other, phone: PhoneModel()))
        try await shot("8-sync-scan", SyncPage(model: other, sync: sync).tint(Color.mark))
        sync.hold(SyncCode.all(SyncCode.text(Data([1])), phone: nil, hint: Data(count: 19)))
        try await shot("8-sync-password", SyncPage(model: other, sync: sync).tint(Color.mark))
        sync.cancel()
        try await shot("8-sync-key", SyncPage(model: other, sync: sync, byKey: true).tint(Color.mark))
        await other.startEmpty(password: Self.onPhone)
        try await wait("the state") { sync.state != nil }
        sync.show(digits: "482913")
        try await shot("8-sync-digits", SyncPage(model: other, sync: sync).tint(Color.mark))
        sync.show(SyncState(possible: true, situation: .on, devices: [.init(id: Data([0x3f, 0xa2, 0x91, 0x0c]), manages: true, isThis: false), .init(id: Data([0xb7, 0x15, 0x4e, 0xd8]), manages: true, isThis: true)], last: Self.now))
        try await shot("8-sync-on", SyncPage(model: other, sync: sync, still: true).tint(Color.mark))
        let (yuki, ken) = (Sharing.Person(id: Data([1]), name: "Yuki", isIn: true), Sharing.Person(id: Data([2]), name: "Ken", isIn: false))
        let people = Sharing(people: [yuki, ken], given: [.init(item: one.id, person: yuki.id, role: .reads)], givenSpaces: [.init(space: "work", person: yuki.id, role: .changes)])
        let on = sync.state
        sync.show(on, people)
        try await shot("9-people", SyncPage(model: other, sync: sync, still: true).tint(Color.mark))
        sync.show(on, people, personCode: SyncCode.text(Data(repeating: 7, count: 32), .person))
        try await shot("9-person-code", NavigationStack { MeetPage(sync: sync, shows: true) }.tint(Color.mark))
        sync.show(on, people, personDigits: "482913")
        try await shot("9-person-digits", NavigationStack { MeetPage(sync: sync) }.tint(Color.mark))
        sync.show(on, people)
        try await shot("9-share", SharePage(model: other, sync: sync, item: one, sharing: people).tint(Color.mark))
        try await shot("9-share-vault", ShareSpacePage(model: other, sync: sync, space: Space(id: "work", name: "Work"), sharing: people).tint(Color.mark))
        try await shot("9-shared", NavigationStack { List { SharingSection(model: other, sync: sync, item: one, sharing: people) } }.tint(Color.mark))
        let edited = Editing(one)
        try await shot("10-edit", EditorPage(model: other, editing: edited).tint(Color.mark))
        let new = Editing()
        (new.draft.title, new.draft.username) = ("Example Shop", "hanako@example.com")
        try await shot("10-new", EditorPage(model: other, editing: new).tint(Color.mark))
        other.lock()
        await other.closing?.value

        phone.show("question")
        try await wait("the question") { phone.asked != nil || phone.isPaired }
        await phone.look()
        try await shot("7-question", RootView(vault: vault, phone: phone, part: .questions))
    }
}
