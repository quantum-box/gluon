import AuthenticationServices
import GluonCore
import SwiftUI

enum SettingsTab { case general, lock, phone, activity, browsers }

struct SettingsView: View {
    let model: AppModel
    let setup: AgentSetup
    let chrome: ChromePage
    @Binding var tab: SettingsTab

    var body: some View {
        TabView(selection: $tab) {
            SettingsPage { GeneralSettings(model: model, setup: setup) }.tabItem { Label("一般", systemImage: "gearshape") }.tag(SettingsTab.general)
            // Nothing is shown that does not work now.
            if model.rules != nil, setup.step == .ready { SettingsPage { LockSettings(model: model) }.tabItem { Label("ロック", systemImage: "lock") }.tag(SettingsTab.lock) }
            if setup.step == .ready { SettingsPage(height: 420) { PhoneSettings(model: model) }.tabItem { Label("スマホ", systemImage: "iphone") }.tag(SettingsTab.phone) }
            // The menu leads here at any time, so it says why there is nothing.
            SettingsPage(height: 480) { ActivitySettings(model: model, ready: setup.step == .ready) }.tabItem { Label("使用の記録", systemImage: "clock.arrow.circlepath") }.tag(SettingsTab.activity)
            SettingsPage(height: 600) { BrowserSettings(chrome: chrome, placed: setup.step != .misplaced) }.tabItem { Label("ブラウザ", systemImage: "globe") }.tag(SettingsTab.browsers)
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
    @AppStorage("textSize") private var size = TextSize.normal
    @State private var asking: Asking

    init(model: AppModel, setup: AgentSetup) {
        (self.model, self.setup) = (model, setup)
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
    /// Chrome keeps the full path of the app.
    let placed: Bool
    @State private var problem: String?

    var body: some View {
        Section("Safari") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Macの「自動入力とパスワード」で、\(nameInSettings)をオンにします。ログイン欄を押すと、Gluonを選べます。パスキーを作るときと、パスキーでログインするときも、同じ設定で使えます。").fixedSize(horizontal: false, vertical: true)
                Button("Macの設定を開く") { ASSettingsHelper.openCredentialProviderAppSettings { e in if e != nil { Task { @MainActor in problem = "開けませんでした。システム設定 → 一般 → 自動入力とパスワード を開いてください" } } } }
                if let problem { Text(problem).styled(.callout).foregroundStyle(Color.bad) }
            }
        }
        Section("Chrome") {
            VStack(alignment: .leading, spacing: 6) {
                Text("今は、Gluonのソースを持っている人だけが使えます。拡張機能はまだアプリに入っていません。ソースは github.com/quantum-box/gluon にあります。").fixedSize(horizontal: false, vertical: true)
                step(1, "Chromeで chrome://extensions を開き、「デベロッパー モード」をオンにします。")
                step(2, "「パッケージ化されていない拡張機能を読み込む」で、ソースの中の chrome/extension を選びます。")
                step(3, "下の「登録する」を押して、Chromeを開き直します。")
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
            }
        }
        .task { chrome.look() }
    }
    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) { Text("\(n)").foregroundStyle(Color.soft).monospacedDigit(); Text(text).fixedSize(horizontal: false, vertical: true) }.accessibilityElement(children: .combine)
    }
}
