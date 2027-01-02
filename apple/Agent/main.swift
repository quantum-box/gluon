import AppKit
import GluonAgentCore
import GluonCore
import GluonPhoneLink
import OSLog

// The agent: the only program that opens the vault. macOS starts it, and it has no window of its own.

let log = Logger(subsystem: Program.agent.id, category: "start")

/// Success, so that macOS does not start it again and again for the same reason.
func refuse(_ why: String) -> Never {
    log.error("\(why, privacy: .public)")
    exit(0)
}

guard let team = Identity.team else { refuse("Not signed by a team, so nobody could be told apart. Not serving.") }
let group = "\(team).\(Program.agent.id)"
// With the wrong group macOS says "not found", which would look like a missing vault.
guard Identity.holds(keychainGroup: group) else { refuse("Signed without the keychain group. Not serving.") }

// Being stopped for tidiness would cost the owner the master password, and naps would delay the lock.
ProcessInfo.processInfo.disableAutomaticTermination("holds the vault")
ProcessInfo.processInfo.disableSuddenTermination()
let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "watches when to lock")

/// Part of what is signed, so no other program can send the phone's letters elsewhere.
let relay = (Bundle.main.object(forInfoDictionaryKey: "GluonRelay") as? String).flatMap(Pair.relay)

/// The same holds for where the sealed vault goes.
let sync = (Bundle.main.object(forInfoDictionaryKey: "GluonSync") as? String).flatMap(Pair.relay)

let agent = Agent(
    folder: .applicationSupportDirectory.appending(path: Program.agent.id, directoryHint: .isDirectory),
    group: group, build: Identity.build, engine: RustVault(), touch: ThisMacTouch(), around: ThisMac(), clipboard: SystemClipboard(),
    rules: Rules(stored: UserDefaults.standard.dictionary(forKey: "rules") ?? [:]), keep: { UserDefaults.standard.set($0.stored, forKey: "rules") },
    trust: TrustKeychain(group: group),
    // Beside the vault's folder and not in it. macOS asks nobody about this place.
    keeper: Keeper(
        usual: .applicationSupportDirectory.appending(path: "\(Program.app.id).backups", directoryHint: .isDirectory),
        stored: UserDefaults.standard.dictionary(forKey: "backups") ?? [:], keep: { UserDefaults.standard.set($0, forKey: "backups") }),
    phone: relay.map { PhoneLine($0, RelayMailbox($0), PhoneKeychain(group: group)) },
    // Two devices find each other through the relay, so there is no sync without it.
    syncer: relay.flatMap { r in sync.map { Syncer(SyncServer($0), RelayMailbox(r)) } },
    leaks: Leaks(PwnedPasswords()),
    own: OwnPasskeys(Bundle.main.object(forInfoDictionaryKey: "GluonPasskey") as? String, BoxKeychain(group: group)))

// How launchd ends us, also when a new version takes over.
signal(SIGTERM, SIG_IGN)
let stop = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
stop.setEventHandler {
    MainActor.assumeIsolated { agent.lock(waiting: true) }
    ssh.close()
    exit(0)
}
stop.activate()

let ssh = SSHDoor(agent, in: .homeDirectory.appending(path: Edition.folder, directoryHint: .isDirectory))
let doors = [Program.app, .autofill, .chromeHost, .safari, .cli].map { Door(agent, for: $0) }
let listeners = doors.compactMap { $0.listener(team: team) }
for l in listeners { l.activate() }
Task { await agent.watch() }
Task {
    var served = true
    while true {
        let serves = ssh.tend()
        if serves != served { log.notice("The socket for git is \(serves ? "ready" : "not ours to use", privacy: .public).") }
        served = serves
        try? await Task.sleep(for: .seconds(5))
    }
}
NSApplication.shared.setActivationPolicy(.accessory)
let window = OurWindow()
let menuBar = MenuBar(agent, window, runout: Runout(of: window.place), keys: SystemKeys())
menuBar.follow()
NSApplication.shared.run()
