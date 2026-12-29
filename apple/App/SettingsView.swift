import AuthenticationServices
import GluonCore
import SwiftUI

enum SettingsTab { case general, lock, phone, backups, activity, browsers }

struct SettingsView: View {
    let model: AppModel
    let setup: AgentSetup
    let chrome: ChromePage
    let suggestions: Suggestions
    var runout: Runout?
    @Binding var tab: SettingsTab

    var body: some View {
        TabView(selection: $tab) {
            SettingsPage { GeneralSettings(model: model, setup: setup, runout: runout) }.tabItem { Label("一般", systemImage: "gearshape") }.tag(SettingsTab.general)
            // Nothing is shown that does not work now.
            if model.rules != nil, setup.step == .ready { SettingsPage { LockSettings(model: model) }.tabItem { Label("ロック", systemImage: "lock") }.tag(SettingsTab.lock) }
            if setup.step == .ready { SettingsPage(height: 420) { PhoneSettings(model: model) }.tabItem { Label("スマホ", systemImage: "iphone") }.tag(SettingsTab.phone) }
            SettingsPage(height: 460) { BackupSettings(model: model, ready: setup.step == .ready) }.tabItem { Label("バックアップ", systemImage: "externaldrive") }.tag(SettingsTab.backups)
            // The menu leads here at any time, so it says why there is nothing.
            SettingsPage(height: 480) { ActivitySettings(model: model, ready: setup.step == .ready) }.tabItem { Label("使用の記録", systemImage: "clock.arrow.circlepath") }.tag(SettingsTab.activity)
            SettingsPage(height: 600) { BrowserSettings(chrome: chrome, suggestions: suggestions, placed: setup.step != .misplaced) }.tabItem { Label("ブラウザ", systemImage: "globe") }.tag(SettingsTab.browsers)
        }
        .task { await model.refreshRules() }
    }
}

struct SettingsPage<Content: View>: View {
    @Environment(\.zoom) private var zoom
    var height: CGFloat = 380
    @ViewBuilder var content: Content
    /// With room for the title and the tabs. The page scrolls.
    static func height(_ wanted: CGFloat, on screen: CGFloat?) -> CGFloat { min(wanted, max((screen ?? .infinity) - 110, 300)) }
    var body: some View {
        VStack(spacing: 0) {
            DummyNotice()
            Form { content }.formStyle(.grouped)
        }
        .styled(.body).buttonStyle(FittedButton()).frame(width: 560 * zoom, height: Self.height(height * zoom, on: NSScreen.main?.visibleFrame.height))
    }
}

struct GeneralSettings: View {
    let model: AppModel
    let setup: AgentSetup
    let runout: Runout?
    @AppStorage("textSize") private var size = TextSize.normal
    @State private var asking: Asking

    init(model: AppModel, setup: AgentSetup, runout: Runout? = nil) {
        (self.model, self.setup, self.runout) = (model, setup, runout)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Section {
            LabeledContent("文字の大きさ") { Segments(name: "文字の大きさ", all: TextSize.allCases.map { ($0, $0.name) }, value: $size) }
            if setup.step == .ready {
                if let rules = model.rules { Toggle("メニューバーに表示する", isOn: rule(\.menuBar, rules, model, asking)).disabled(asking.waiting) }
                LabeledContent("Gluonの常駐") {
                    HStack {
                        Text("動いています").foregroundStyle(Color.soft)
                        Button("ログイン項目を開く") { setup.openSettings() }
                    }
                }
            }
        } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
        if let runout { Section { life(runout) } }
    }

    private func life(_ r: Runout) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("このGluonの署名の期限") { Text(StoppedPage.day(r.day)).foregroundStyle(r.isNear() ? Color.warn : .soft) }
            if r.isNear() { Label(r.warning, systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
            Text("期限を過ぎると、Gluonは開けなくなります。その前に、ソースの apple/install.sh で入れ直してください。保管庫はそのまま残ります。").help()
        }
    }
}

extension Runout {
    @MainActor var warning: String {
        isOver() ? "署名の期限が切れました。終了すると、もう開けません。Gluonを入れ直してください" : "\(StoppedPage.day(day))に期限が切れて、Gluonを開けなくなります。その前に入れ直してください"
    }
}

struct LockSettings: View {
    let model: AppModel
    @State private var asking: Asking

    init(model: AppModel) {
        self.model = model
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        if let rules = model.rules {
            Section {
                Picker("使わないとき", selection: rule(\.idleMinutes, rules, model, asking)) { ForEach(1...Rules.longest, id: \.self) { Text("\($0)分でロック") } }
                if model.canUseTouch { Toggle("Touch IDで開く", isOn: rule(\.touch, rules, model, asking)) }
            } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
            Section { Text("スリープ、画面のロック、開いて8時間でも必ずロックします。Macの再起動の後は、いつもマスターパスワードが要ります。").help() }
        }
    }
}

struct BackupSettings: View {
    let model: AppModel
    var ready = true
    @State private var asking: Asking
    @State private var chooser = Chooser()

    init(model: AppModel, ready: Bool = true) {
        (self.model, self.ready) = (model, ready)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        Group {
            if ready, let b = model.backups {
                Section {
                    LabeledContent("最後のバックアップ") { Text(last(b)).foregroundStyle(Color.soft) }
                    if let p = b.problem {
                        LabeledContent {
                            Button("もう一度試す") { use(b.isUsual ? nil : URL(filePath: b.folder), "もう一度試します") }.disabled(asking.waiting)
                        } label: { Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true) }
                    }
                    folder(b)
                } footer: { if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } } }
                if !b.old.isEmpty { Section { left(b.old) } }
                Section { explanation }
            } else { Section { Text(ready ? "まだ分かりません。" : "Gluonの常駐が動いていないので、作れません。").foregroundStyle(Color.soft) } }
        }
        .task { await model.refreshBackups() }
        .onDisappear { chooser.close() }
    }

    private func folder(_ b: Backups) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("保存先")
            Stored(b.folder.visible).foregroundStyle(Color.soft)
            HStack {
                Button("変える…") { choose() }.disabled(asking.waiting || chooser.isOpen)
                if !b.isUsual { Button("いつもの場所に戻す") { use(nil) }.disabled(asking.waiting) }
                Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: b.folder)]) }.disabled(b.last == nil)
            }
            Text(b.isUsual ? "このMacの中なので、Macが壊れると一緒になくなります。外付けディスクのフォルダに変えるか、「バックアップを作る…」で別のディスクにも置いてください。" : "変える前の場所にあるバックアップは、鍵を入れ替えるまで残ります。").help()
        }
    }

    private func left(_ folders: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("昔のパスワードで開けるバックアップが、まだ残っているかもしれません", systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
            ForEach(folders, id: \.self) { Stored($0.visible).foregroundStyle(Color.soft) }
            Text("新しいパスワードで開いている間に、次のバックアップを確かめてから消します。外付けディスクなら、つないでから、ロックして開き直してください。消えないときは、「Gluon-auto-」で始まる古いファイルを、Finderで消してください。").help()
        }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("保管庫を開いている間に、変わったところがあれば自動で作ります。多くても1時間に1回です。1日に1つ、新しい方から\(Backups.days)日分を残します。作るたびに、読み返して確かめます。").help()
            Text("暗号化したままです。開くには、そのときのマスターパスワードか復旧コードが要ります。消した項目も、前のバックアップには残っています。").help()
            Text("パスワードと鍵を入れ替えたとき: 新しいパスワードで開いて、新しいバックアップを確かめるまで、前のものを残します。その後、昔のパスワードで開ける自動バックアップを消します。外してあるディスクのものは、つないでから次に作るときに消します。自分で作ったものと、ほかの場所へ写したものは消しません。").help()
        }
    }

    private func last(_ b: Backups) -> String {
        guard let day = b.last else { return "まだありません。項目があれば、開いている間に作ります" }
        let time = day.formatted(.verbatim("\(hour: .defaultDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
        return "\(StoppedPage.day(day)) \(time)　\(b.items)件"
    }

    private func choose() {
        Task {
            let panel = NSOpenPanel()
            (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories, panel.prompt) = (false, true, true, "ここに保存する")
            if let f = await chooser.ask(panel) { use(f) }
        }
    }
    private func use(_ f: URL?, _ done: String = "次のバックアップから、ここに保存します") {
        Task {
            await asking(refused: "変えていません") {
                try await model.setBackupFolder(f)
                return done
            }
        }
    }
}

/// Shows what the agent does, not what was clicked, until it has said yes.
@MainActor private func rule<T>(_ path: WritableKeyPath<Rules, T>, _ rules: Rules, _ model: AppModel, _ asking: Asking) -> Binding<T> {
    Binding { rules[keyPath: path] } set: {
        var new = rules
        new[keyPath: path] = $0
        Task {
            await asking(refused: "取り消しました。何も変えていません") {
                try await model.setRules(new)
                return nil
            }
        }
    }
}

struct BrowserSettings: View {
    let chrome: ChromePage
    let suggestions: Suggestions
    /// Chrome keeps the full path of the app.
    let placed: Bool
    @State private var problem: String?
    @State private var copied = false

    var body: some View {
        Section("Safari") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Macの「自動入力とパスワード」で、\(nameInSettings)をオンにします。ログイン欄を押すと、Gluonを選べます。パスキーは、SafariでもChromeでも、この設定で使います（Chromeでは、まだ試していません）。").fixedSize(horizontal: false, vertical: true)
                Button("Macの設定を開く") { ASSettingsHelper.openCredentialProviderAppSettings { e in if e != nil { Task { @MainActor in problem = "開けませんでした。システム設定 → 一般 → 自動入力とパスワード を開いてください" } } } }
                if let problem { Text(problem).styled(.callout).foregroundStyle(Color.bad) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("ログイン欄の下に、Gluonのユーザー名を候補として出す", isOn: Binding { suggestions.on } set: { suggestions.set($0) })
                Text("オンの間は、サイトのアドレス、ユーザー名、項目を見分ける番号（パスキーでは、その番号も）をmacOSが保管庫の外に覚えます。Gluonをロックしても残ります。パスワード、コード、項目の名前は渡しません。オフにすると、渡したものをすべて消します。").help()
                if let n = suggestions.note { Text(n).styled(.callout).fixedSize(horizontal: false, vertical: true) }
                if let p = suggestions.problem { Text(p).styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true) }
            }
        }
        Section("Chrome") {
            VStack(alignment: .leading, spacing: 10) {
                step(1, "Chromeのアドレス欄に次の文字を貼り付けて開き、右上の「デベロッパー モード」をオンにします。オフに戻すと拡張機能も止まるので、オンのままにします。") {
                    Text(verbatim: ChromePage.address).styled(.callout, mono: true).textSelection(.enabled)
                    Button(copied ? "コピーしました" : "コピー") {
                        Clip.put(ChromePage.address)
                        copied = true
                    }.accessibilityLabel("\(ChromePage.address) をコピー")
                }
                step(2, "Gluonの中の拡張機能のフォルダを、Finderから、Chromeのその画面に重ねて放します。") {
                    Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([chrome.extensionFolder]) }.disabled(!placed)
                }
                step(3, "下の「登録する」を押します。Chromeで開いていたページは、読み込み直してください。") { EmptyView() }
            }
            LabeledContent("今の状態") {
                switch chrome.state {
                case .none: Text("登録していません")
                case .ours: Label("登録しています", systemImage: "checkmark").foregroundStyle(Color.mark)
                case .other: Label("ほかの場所のGluonが登録されています", systemImage: "exclamationmark.triangle").foregroundStyle(Color.warn)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(chrome.state == .other ? "「登録する」を押すと、このファイルを次の内容に置き換えます。" : "「登録する」を押すと、次のファイルを1つだけ書きます。").fixedSize(horizontal: false, vertical: true)
                Text(verbatim: chrome.file).styled(.callout, mono: true).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("書く内容を見る") {
                    Text(verbatim: chrome.contents).styled(.callout, mono: true).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                }
                if !placed { Text("先に、Gluonを「アプリケーション」フォルダに移してください。").styled(.callout).foregroundStyle(Color.warn) }
                if let p = chrome.problem { Text(p).styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Button("登録する") { chrome.install() }.disabled(chrome.state == .ours || !placed)
                    Button("登録を消す") { chrome.remove() }.disabled(chrome.state == .none)
                }
                Text("「登録を消す」は、このファイルだけを消します。拡張機能は、Chromeの画面で外してください。").help()
                Text("Gluonを新しくしたあとは、Chromeの拡張機能の画面で、Gluonの再読み込みボタン（丸い矢印）を押し、開いていたページも読み込み直してください。押すまで、Chromeでは入力できないことがあります。").help()
                Text("前に、ソースのフォルダから拡張機能を読み込んだときは、再読み込みしても、そのフォルダの古いままです。手順の2をもう一度行うと、Gluonの中のものに替わります。").help()
            }
        }
        .task { chrome.look() }
    }
    private func step(_ n: Int, _ text: String, @ViewBuilder _ act: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").foregroundStyle(Color.soft).monospacedDigit()
            VStack(alignment: .leading, spacing: 6) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) { act() }
            }
        }
    }
}
