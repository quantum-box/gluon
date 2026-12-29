import GluonPhoneLink
import LocalAuthentication
import Observation
import UIKit
import UserNotifications

@MainActor @Observable final class PhoneModel {
    enum Told: Equatable { case nothing, good(String), bad(String) }

    private(set) var isPaired = false
    private(set) var asked: Asked?
    private(set) var told = Told.nothing
    private(set) var working = false
    private(set) var canNotify = true
    @ObservationIgnored private var approver: Approver?
    @ObservationIgnored private var answered: Set<Data> = []
    @ObservationIgnored private var bond: Bond?

    init() {
        if let b = Bond.load(), let key = try? EnclaveKey(stored: b.key) { (bond, approver, isPaired) = (b, Approver(b.pair, key, RelayMailbox(b.pair.relay)), true) }
    }

    /// Whatever was read by the camera.
    func pair(_ code: String) async {
        guard !working else { return }
        guard let pair = Pair(code: code) else { return told = .bad("GluonのQRコードではありません。Macの「スマホを追加」の画面のものを読み取ってください") }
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
            (self.bond, approver, isPaired, told) = (bond, new, true, .good("Macに送りました。Macの画面で、登録を許可してください"))
            await askToNotify()
        } catch { told = .bad(Self.why(error)) }
    }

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
        while !Task.isCancelled {
            await look()
            try? await Task.sleep(for: .seconds(2))
        }
    }
    func look() async {
        guard let approver, !working else { return }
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
        guard a.question.until > Date() else { return (asked, told) = (nil, .bad("時間切れです。何も渡していません")) }
        working = true
        defer { working = false }
        do {
            if yes { try await approver.allow(a) } else { try await approver.refuse(a) }
            answered.insert(a.question.id)
            (asked, told) = (nil, .good(yes ? "「許可」を送りました。結果はMacの「使用の記録」で見られます" : "断りました"))
        } catch { told = .bad(Self.why(error)) }
    }

    private static func why(_ error: any Error) -> String {
        switch error {
        case let e as LAError where [.userCancel, .appCancel, .systemCancel].contains(e.code): "取り消しました。まだ答えていません"
        case let e as LAError where [.biometryNotEnrolled, .biometryNotAvailable, .passcodeNotSet].contains(e.code): "Face IDかTouch IDを使えるようにしてください"
        case is LAError: "本人を確かめられませんでした。まだ答えていません"
        case is URLError: "中継サーバーにつながりません。通信を確かめてください"
        default: "できませんでした。Face IDの登録を変えたときは、つなぎ直してください"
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
                id: Data([1]), text: "vltコマンドから、ロック中の保管庫を一度だけ開き、項目「GitHub」の欄「credential」を、ターミナルのプログラムにそのままの文字で出力（呼び出したのは「node」、その親は「claude」。この名前は未確認）",
                until: Date() + 100, lock: key.publicKey.x963Representation, half: nil)
            try? await box.put(pair.seal(try JSONEncoder().encode(q), as: .question), at: pair.place(.question))
        }
    }
    #endif
}
