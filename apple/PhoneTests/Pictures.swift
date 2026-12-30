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
        vault.choose(try backup())
        let b = try XCTUnwrap(vault.backup)
        try await shot("2-bring", BringView(model: vault, backup: b).tint(Color.mark))
        await vault.bring(b, password: Self.onMac, new: Self.onMac)
        try await shot("3-items", RootView(vault: vault, phone: phone))
        try await shot("3-items-dark", dark: true, RootView(vault: vault, phone: phone))
        let one = try XCTUnwrap(vault.items.first { $0.name == "GitHub" })
        try await shot("4-item", NavigationStack { ItemPage(model: vault, item: one) }.tint(Color.mark))
        try await shot("4-item-dark", dark: true, NavigationStack { ItemPage(model: vault, item: one) }.tint(Color.mark))
        await vault.lockHere()
        try await shot("5-locked", VaultView(model: vault).tint(Color.mark))

        // As when the owner goes to Safari.
        vault.lock()
        await vault.closing?.value
        let fill = FillModel(home)
        fill.start(.fill(.password, .address("https://github.com/login"))) { _ in }
        try await wait("the choices") { fill.step != .looking }
        guard case .choices = fill.step else { return XCTFail("\(fill.step)") }
        try await shot("6-fill", FillView(model: fill) {})
        fill.leave()

        phone.show("question")
        try await wait("the question") { phone.asked != nil || phone.isPaired }
        await phone.look()
        try await shot("7-question", RootView(vault: vault, phone: phone, part: .questions))
    }
}
