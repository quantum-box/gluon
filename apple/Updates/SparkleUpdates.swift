import AppKit
import GluonCore
import Observation
import Sparkle

/// New versions, by Sparkle. Info.plist holds its rules; see release.yml.
@MainActor @Observable
final class SparkleUpdates: NSObject, Updates, SPUUpdaterDelegate {
    private(set) var automatic = false
    private let model: AppModel
    private let setup: AgentSetup
    @ObservationIgnored private var sparkle: SPUStandardUpdaterController?

    /// Nil without a key: then nothing could tell a real version from a false one.
    init?(_ model: AppModel, _ setup: AgentSetup) {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String, !key.isEmpty else { return nil }
        (self.model, self.setup) = (model, setup)
        super.init()
    }

    /// Only an app in its final place can be replaced there.
    func start() {
        guard sparkle == nil, Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        sparkle = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        look()
    }

    func look() { automatic = sparkle?.updater.automaticallyChecksForUpdates ?? false }
    func set(automatic: Bool) {
        sparkle?.updater.automaticallyChecksForUpdates = automatic
        look()
    }
    func check() { sparkle?.checkForUpdates(nil) }

    // MARK: Around the exchange. By their names in Objective-C, because Sparkle leaves out what it does not find.

    /// What the owner is in the middle of would be lost.
    @objc(updaterShouldRelaunchApplication:)
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard model.job != nil || model.hasUnsaved else { return true }
        // Sparkle is still in the middle of asking.
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = L("Gluon was not updated")
            alert.informativeText = L("Finish what you are doing in the window first. Then check for updates again.")
            alert.addButton(withTitle: L("OK"))
            alert.runModal()
        }
        return false
    }

    /// As install.sh does it: the vault is locked and its agent gone before anything is exchanged.
    @objc(updater:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock goOn: @escaping () -> Void) -> Bool {
        Task {
            await model.locked()
            await setup.stop()
            // The new app starts its own agent without asking, as on the first day.
            UserDefaults.standard.set(false, forKey: GluonApp.worked)
            goOn()
        }
        return true
    }

    /// Still here, so it was not exchanged. Does nothing if the agent was not stopped.
    @objc(updater:didFinishUpdateCycleForUpdateCheck:error:)
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor check: SPUUpdateCheck, error: (any Error)?) {
        look()
        Task { await setup.goOn() }
    }
}
