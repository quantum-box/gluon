import AppKit
import GluonCore
import SwiftUI

private let restoreCost = "失うもの: バックアップより後の変更"
private struct OtherWays<Ways: View>: View {
    @ViewBuilder var ways: Ways
    var body: some View {
        Text("ほかの方法").fontWeight(.semibold).padding(.top, 24).padding(.bottom, 6)
        Hairline()
        ways
    }
}
private struct StartOverWay: View {
    let model: AppModel
    var body: some View { Way("空の保管庫で新しく始める…", "失うもの: 今までの項目すべて。ファイルは消さずに残します") { model.begin(.startOver) } }
}

/// The vault was stopped before it was opened. Must be replaced on every lock, because it holds what the
/// owner typed.
struct StoppedPage: View {
    let model: AppModel
    @State private var job: Job
    @State private var vaults: [Rescuable]?
    @State private var chosen: Data?
    @State private var problem: String?

    init(model: AppModel) {
        self.model = model
        _job = State(initialValue: Job(.rescue, model))
    }

    private var why: String {
        switch model.refused {
        case .rollbackRejected: "前に見たときより古い状態に戻っています。古いコピーに置き換わったか、差し替えられた可能性があります。"
        case .anchorMissing: "最新かどうかを確かめる控えがありません。新しいMacに移したときにも起きます。"
        case .integrityFailure: "保管庫の中身が書き換えられているか、壊れています。"
        default: "ファイルか控えに、前と違うところがあります。"
        }
    }

    var body: some View {
        switch model.refused {
        case .trialFormat: trial
        case .unsupportedFormat: newer
        default: stopped
        }
    }

    /// From before the format was fixed, so there is nothing in it to be saved.
    private var trial: some View {
        TroublePage(symbol: "testtube.2", title: "試作版の保管庫です", facts: [
            ("起きたこと", "この保管庫は、保存の形が決まる前の試作版で作ったものです。ダミーを入れるためのものだったので、今のGluonでは開けません。壊れたのではありません。"),
            ("今の状態", "Gluonは何も書き換えていません。"),
            ("次にすること", "空の保管庫で新しく始めます。古いファイルは消さずに残します。新しい保管庫は、これから先の版でも開けます。"),
        ]) {
            HStack(spacing: 10) {
                MainButton("新しく始める…", key: "↩") { model.begin(.startOver) }.keyboardShortcut(.defaultAction)
                SideButton("もう一度確かめる") { Task { await model.start() } }
            }.padding(.top, 20)
        }
    }

    /// Nothing is wrong with it. Whatever this program did now could lose what it does not know.
    private var newer: some View {
        TroublePage(symbol: "arrow.up.circle", title: "新しい版のGluonが要ります", facts: [
            ("起きたこと", "この保管庫には、新しい版のGluonで作った内容が入っています。壊れたのではありません。"),
            ("今の状態", "Gluonは何も書き換えていません。"),
            ("次にすること", "Gluonを新しい版に替えてから、もう一度開きます。"),
        ]) {
            MainButton("もう一度確かめる", key: "↩") { Task { await model.start() } }.keyboardShortcut(.defaultAction).padding(.top, 20)
            OtherWays {
                Way("バックアップから復元…", restoreCost) { model.begin(.restore) }
                StartOverWay(model: model)
            }
        }
    }

    private var stopped: some View {
        Group {
            if let vaults, vaults.isEmpty { missing } else {
                TroublePage(symbol: "hand.raised", title: "保管庫を開く前に止めました", facts: [
                    ("起きたこと", why), ("今の状態", "Gluonは何も書き換えていません。"),
                    ("次にすること", "パスワードを入れて、何件読めるかを調べます。調べるだけでは、何も変わりません。"),
                ]) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let vaults, vaults.count > 1 {
                            Picker("調べる保管庫", selection: $chosen) {
                                ForEach(vaults) { v in Text("\(v.inUse ? "使っていたもの" : "ほかの保管庫")　\(Self.day(v.changed))").tag(Data?.some(v.id)) }
                            }.pickerStyle(.radioGroup).labelsHidden()
                            Text("ファイルの日付です。見分ける手がかりで、証拠にはなりません。").help()
                        }
                        if let problem { Problem("調べられませんでした", problem) }
                        EntryField("今までのマスターパスワード", $job.entry, problem: job.problem, submit: examine) {
                            MainButton("中身を調べる", key: "↩", busy: job.busy, action: examine).disabled(!job.ready || chosen == nil).fixedSize()
                        }
                    }
                    .disabled(job.busy).padding(.top, 20)
                    OtherWays {
                        Way("もう一度確かめる", "失うものはありません。ファイルを戻した後などに") { Task { await model.start() } }
                        Way("バックアップから復元…", restoreCost) { model.begin(.restore) }
                        StartOverWay(model: model)
                    }
                    .disabled(job.busy)
                }
            }
        }
        .task {
            do { vaults = try await model.rescuable() } catch { problem = AppModel.describe(error) }
            chosen = vaults?.first?.id
        }
    }

    private var missing: some View {
        TroublePage(symbol: "questionmark.folder", title: "保管庫のファイルが見つかりません", facts: [
            ("起きたこと", "消されたか、別の場所へ移された可能性があります。"), ("今の状態", "Gluonは何も書き換えていません。"),
            ("次にすること", "バックアップがあれば、そこから復元します。ファイルを戻せるなら、戻してから「もう一度確かめる」を押します。"),
        ]) {
            HStack(spacing: 10) {
                MainButton("バックアップから復元…", key: "↩") { model.begin(.restore) }.keyboardShortcut(.defaultAction)
                SideButton("もう一度確かめる") { Task { await model.start() } }
            }.padding(.top, 20)
            OtherWays { StartOverWay(model: model) }
        }
    }

    private func examine() {
        guard let v = vaults?.first(where: { $0.id == chosen }) else { return }
        Task { await job.examine(v) }
    }
    static func day(_ d: Date) -> String {
        d.formatted(.verbatim("\(year: .defaultDigits)/\(month: .twoDigits)/\(day: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
    }
}

/// Nothing is wrong with the vault as far as anyone knows. Only the password is missing.
struct CannotOpenPage: View {
    let model: AppModel
    let useCode: () -> Void
    let back: () -> Void
    var body: some View {
        TroublePage(symbol: "questionmark.circle", title: "開けないとき", facts: [
            ("今の状態", "保管庫は、これからもこのMacに残ります。パスワードか復旧コードが見つかれば、後からでも開けます。"), ("次にすること", "復旧コードのファイルか紙があれば、それで開けます。開いた後に、新しいパスワードに替えます。"),
            ("知っておくこと", "パスワードも復旧コードもないと、中身を取り出す方法はありません。"),
        ]) {
            HStack(spacing: 10) {
                MainButton("復旧コードで開く", key: "↩", action: useCode).keyboardShortcut(.defaultAction)
                SideButton("戻る", key: "esc", action: back).keyboardShortcut(.cancelAction)
            }.padding(.top, 20)
            OtherWays {
                Way("バックアップから復元…", "作ったときのパスワードか復旧コードが要ります。\(restoreCost)") { model.begin(.restore) }
                StartOverWay(model: model)
            }
        }
    }
}

/// The way to the vault does not work. Never offers to replace a vault that may be fine.
struct UnreachablePage: View {
    let why: Failure
    let setup: AgentSetup
    let retry: () -> Void
    /// Replaces a background part that does not answer as it should.
    let again: () -> Void

    var body: some View {
        switch why {
        case .unreachable, .outdated, .impostor:
            TroublePage(symbol: "exclamationmark.triangle", title: "Gluonの常駐につながりません", facts: why == .impostor ? [
                ("起きたこと", "別のプログラムがGluonを名乗っています。"), ("今の状態", "秘密は送っていません。"),
                ("次にすること", "Gluonを更新した直後なら、「つなぎ直す」で直ることがあります。心当たりがなければ、パスワードを入れずにGluonを終了してください。"),
            ] : [
                ("起きたこと", why == .outdated ? "Gluonの常駐が、画面とは違う版です。" : "保管庫を預かる部分から、返事がありません。"), ("今の状態", "保管庫が開いているかどうかは、ここからは分かりません。"),
                ("次にすること", "つなぎ直します。続くときは、Macを再起動してください。再起動すると、保管庫は必ず閉じます。"),
            ]) {
                HStack(spacing: 10) {
                    // Not one press away if somebody else may be answering.
                    MainButton("つなぎ直す", key: why == .impostor ? nil : "↩", action: again).keyboardShortcut(why == .impostor ? nil : .defaultAction)
                    SideButton("ログイン項目を開く") { setup.openSettings() }
                }.padding(.top, 20)
            }
        case .unsigned:
            TroublePage(symbol: "signature", title: "このGluonでは保管庫を開けません", facts: [
                ("起きたこと", "このGluonは署名されていません。画面と常駐が、互いを確かめられません。"), ("今の状態", "保管庫には触れていません。"), ("次にすること", "署名した版のGluonを使ってください。"),
            ]) { EmptyView() }
        default:
            TroublePage(symbol: "externaldrive.badge.exclamationmark", title: "今は保管庫を読めません", facts: [
                ("起きたこと", why == .storage ? "ディスクを読み書きできません。" : why == .busy ? "ほかの処理が保管庫を使っています。" : why.message),
                ("今の状態", "保管庫がなくなったわけではありません。"),
                ("次にすること", why == .storage ? "ディスクの空きを確かめてから、もう一度試します。" : "少し待ってから、もう一度試します。"),
            ]) { MainButton("もう一度確かめる", key: "↩", action: retry).keyboardShortcut(.defaultAction).padding(.top, 20) }
        }
    }
}

/// macOS does not let the background part run, although it did before.
struct NotAllowedPage: View {
    let setup: AgentSetup
    var body: some View {
        switch setup.step {
        case .misplaced:
            TroublePage(symbol: "folder", title: "Gluonの場所を変えてください", facts: [
                ("起きたこと", "Gluonが「アプリケーション」フォルダの外にあります。"), ("今の状態", "保管庫には触れていません。"),
                ("次にすること", "Gluonを「アプリケーション」フォルダに移してから、開き直してください"),
            ]) { MainButton("Finderで表示", key: "↩") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }.keyboardShortcut(.defaultAction).padding(.top, 20) }
        case .refusedByMac(let why):
            TroublePage(symbol: "switch.2", title: "Gluonの常駐を登録できませんでした", facts: [
                ("起きたこと", why), ("今の状態", "保管庫の中身は消えません。"),
                ("次にすること", "もう一度試します。続くときは、システム設定の「ログイン項目と機能拡張」で\(nameInSettings)をオフにしてから、オンに戻してください。それでもだめなら、Macからログアウトします。"),
            ]) {
                HStack(spacing: 10) {
                    MainButton("もう一度試す", key: "↩") { Task { await setup.registerAgain() } }.keyboardShortcut(.defaultAction)
                    SideButton("システム設定を開く") { setup.openSettings() }
                }.padding(.top, 20)
            }
        default:
            TroublePage(symbol: "switch.2", title: "常駐の許可がオフになっています", facts: [
                ("起きたこと", "Macの設定で、Gluonの常駐がオフになっています。"), ("今の状態", "オンにするまで、保管庫を開けません。"),
                ("次にすること", "システム設定 → 一般 → ログイン項目と機能拡張で、\(nameInSettings)をオンにします。オンになると、自動で戻ります。"),
            ]) {
                HStack(spacing: 10) {
                    MainButton("システム設定を開く", key: "↩") { Task { await setup.allow() } }.keyboardShortcut(.defaultAction)
                    SideButton("もう一度確かめる") { Task { await setup.look() } }
                }.padding(.top, 20)
            }
        }
    }
}
