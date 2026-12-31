import SwiftUI
import XCTest

@MainActor final class CameraTests: XCTestCase {
    /// Only what is on a row runs. Without one, the owner was never asked, and nothing was shown.
    func testTheOwnerIsAskedForTheCamera() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let asked = expectation(description: "asked for the camera")
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Form {
            Section { Text(verbatim: "above") }
            CameraSection(found: { _ in }, supported: true, ask: {
                asked.fulfill()
                return false
            })
        })
        window.makeKeyAndVisible()
        await fulfillment(of: [asked], timeout: 10)
        window.isHidden = true
    }
}
