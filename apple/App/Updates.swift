import GluonCore
import SwiftUI

/// Where new versions come from. Only the Gluon for other people has any; see Updates/SparkleUpdates.swift.
@MainActor protocol Updates: AnyObject {
    /// Looks by itself, once a day.
    var automatic: Bool { get }
    func set(automatic: Bool)
    /// The owner may have answered Sparkle's own question meanwhile.
    func look()
    func check()
}

struct UpdateSettings: View {
    let updates: any Updates

    var body: some View {
        Section {
            Toggle(L("Look for new versions every day"), isOn: Binding { updates.automatic } set: { updates.set(automatic: $0) })
            Button(L("Check for Updates…")) { updates.check() }
            Text(L("Gluon asks GitHub for the list of versions, so GitHub sees the network address of your Mac. Nothing from your vault is sent. A new version is installed only after you agree. The vault is locked for that, and it stays as it is.")).help()
        }
        .task { updates.look() }
    }
}
