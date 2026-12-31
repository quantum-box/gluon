import AVFoundation
import GluonPhoneLink
import LocalAuthentication
import Observation
import UIKit
import UserNotifications

@MainActor @Observable final class PhoneModel: Answering {
    enum Told: Equatable { case nothing, good(String), bad(String) }

    private(set) var isPaired = false
    private(set) var asked: Asked?
    private(set) var told = Told.nothing
    private(set) var working = false
    private(set) var canNotify = true
    @ObservationIgnored private var approver: Approver?
    @ObservationIgnored private var answered: Set<Data> = []
    @ObservationIgnored private var bond: Bond?
    /// The Mac has heard of it. Counts once the owner has compared the digits.
    @ObservationIgnored private var offered: (bond: Bond, approver: Approver)?

    init() {
        if let b = Bond.load(), let key = try? EnclaveKey(stored: b.key) { (bond, approver, isPaired) = (b, Approver(b.pair, key, RelayMailbox(b.pair.relay)), b.waits != true) }
    }

    /// Asked before the scanner is on the screen: it does not start by itself once the owner has said yes.
    func mayScan() async -> Bool {
        told = .nothing
        if await AVCaptureDevice.requestAccess(for: .video) { return true }
        told = .bad(String(localized: "Allow the camera for this app in the iPhone’s Settings, then try again."))
        return false
    }

    /// Whatever was read by the camera.
    func pair(_ code: String) async {
        guard !working else { return }
        guard let pair = Pair(code: code) else { return told = .bad(String(localized: "This isn’t a Gluon QR code. Scan the one shown under “Add a Phone” on your Mac.")) }
        (working, told) = (true, .nothing)
        defer { working = false }
        do {
            let key = try EnclaveKey()
            let (new, bond) = (Approver(pair, key, RelayMailbox(pair.relay)), Bond(pair: pair, key: key.stored))
            try bond.save()
            do { try await new.hello(from: UIDevice.current.name) } catch {
                Bond.remove()
                throw error
            }
            (self.bond, approver, isPaired, told) = (bond, new, true, .good(String(localized: "Sent to your Mac. Now approve this phone on your Mac’s screen.")))
            await askToNotify()
        } catch { told = .bad(Self.why(error)) }
    }

    func offer(_ code: String) async {
        offered = nil
        // Without Face ID or Touch ID there is no key, and the vault still comes.
        guard !isPaired, !working, let pair = Pair(beside: code), let key = try? EnclaveKey() else { return }
        let new = Approver(pair, key, RelayMailbox(pair.relay))
        offered = (Bond(pair: pair, key: key.stored, waits: true), new)
        do { try await new.hello(from: UIDevice.current.name) } catch { offered = nil }
    }
    func takeUp() async {
        guard let (new, by) = offered, !isPaired else { return }
        offered = nil
        do { try new.save() } catch { return }
        (bond, approver, told) = (new, by, .good(String(localized: "Sent to your Mac. Now approve this phone on your Mac’s screen.")))
    }
    /// The owner may have said no at the Mac, where this phone cannot see it. So it is connected only once the Mac says so.
    private func hear() async {
        guard let approver, var mine = bond else { return }
        var yes = (try? await approver.question()) != nil
        if !yes { yes = (try? await approver.welcomed()) == true }
        guard yes, !isPaired, bond?.pair == mine.pair else { return }
        mine.waits = nil
        try? mine.save()
        (bond, isPaired, told) = (mine, true, .nothing)
        Task { await askToNotify() } // a question does not wait for that answer
    }
    func withdraw() { offered = nil }

    /// Also each time the app is opened: Apple may have given the phone another name, and the server forgets.
    func askToNotify() async {
        guard bond != nil else { return }
        canNotify = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        if canNotify { UIApplication.shared.registerForRemoteNotifications() }
    }
    func registered(_ token: Data?) async {
        guard let pair = bond?.pair else { return }
        guard let token else { return canNotify = false }
        do {
            try await RelayMailbox(pair.relay).wake(token: token.map { String(format: "%02x", $0) }.joined(), at: pair.place(.question))
        } catch { canNotify = false }
    }

    func unpair() {
        let pair = bond?.pair
        Bond.remove()
        (bond, approver, isPaired, asked, told) = (nil, nil, false, nil, .nothing)
        if let pair { Task { try? await RelayMailbox(pair.relay).wakeNoMore(at: pair.place(.question)) } }
    }

    /// While the app is on the screen.
    func watch() async {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications() // the question is here, or over
        while !Task.isCancelled {
            await look()
            try? await Task.sleep(for: .seconds(2))
        }
    }
    func look() async {
        if !isPaired, !working { await hear() }
        guard let approver, isPaired, !working else { return }
        do {
            let new = try await approver.question()
            guard !working else { return }
            let next = new.flatMap { answered.contains($0.question.id) ? nil : $0 }
            if next != nil, next != asked { told = .nothing }
            asked = next
        } catch is CancellationError {} catch { if asked == nil { told = .bad(Self.why(error)) } }
    }

    func answer(_ yes: Bool, _ a: Asked) async {
        guard let approver, !working, asked == a else { return }
        guard a.question.until > Date() else { return (asked, told) = (nil, .bad(String(localized: "Time ran out. Nothing was handed over."))) }
        working = true
        defer { working = false }
        do {
            if yes { try await approver.allow(a) } else { try await approver.refuse(a) }
            answered.insert(a.question.id)
            (asked, told) = (nil, .good(yes ? String(localized: "Sent your approval. You can see the result on your Mac under “Activity”.") : String(localized: "Declined.")))
        } catch { told = .bad(Self.why(error)) }
    }

    private static func why(_ error: any Error) -> String {
        switch error {
        case let e as LAError where [.userCancel, .appCancel, .systemCancel].contains(e.code): String(localized: "Canceled. You haven’t answered yet.")
        case let e as LAError where [.biometryNotEnrolled, .biometryNotAvailable, .passcodeNotSet].contains(e.code): String(localized: "Set up Face ID or Touch ID on this iPhone.")
        case is LAError: String(localized: "Couldn’t confirm it’s you. You haven’t answered yet.")
        case is URLError: String(localized: "Can’t reach the relay server. Check your connection.")
        default: String(localized: "That didn’t work. If you changed Face ID on this iPhone, disconnect and connect again.")
        }
    }

    #if targetEnvironment(simulator)
    /// To look at the screens. There is no camera, and nothing here is in the app for a phone.
    func show(_ example: String) {
        guard example != "start" else { return }
        isPaired = true
        guard example == "question" else { return }
        let box = Example()
        let (pair, key) = (Pair(relay: URL(string: "https://relay.example")!), Example.Key())
        approver = Approver(pair, key, box)
        Task {
            let q = Question(
                id: Data([1]), text: String(localized: "From the vlt command: open the locked vault once and output the field “credential” of the item “GitHub” as plain text to a program in the terminal (called by “node”, whose parent is “claude”; these names are unverified)"),
                until: Date() + 100, lock: key.publicKey.x963Representation, half: nil)
            try? await box.put(pair.seal(try JSONEncoder().encode(q), as: .question), at: pair.place(.question))
        }
    }
    #endif
}
