import SwiftUI
import UserNotifications

@main struct PhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: Delegate
    @State private var model = PhoneModel()
    @State private var vault = VaultModel()

    var body: some Scene {
        WindowGroup {
            RootView(vault: vault, phone: model)
                .onAppear { vault.sync?.answering = model }
                .onAppear { delegate.registered = { token in Task { await model.registered(token) } } }
                #if targetEnvironment(simulator)
                .task { model.show(UserDefaults.standard.string(forKey: "example") ?? "start") }
                #endif
        }
    }
}

final class Delegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var registered: (Data?) -> Void = { _ in }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) { registered(token) }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) { registered(nil) }
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }
    /// The app already shows the question.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.sound] }
}
