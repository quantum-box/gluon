import AppKit
import GluonCore
import SwiftUI

/// What stands in front of the open vault. The toolbar, the page and the menus all use it. Goes with the vault.
@MainActor @Observable
final class Desk {
    enum Sheet: Identifiable {
        case add(name: String), edit(Item)
        case delete(Item), openPlain(URL), restore
        case rule(Item, Rule?), makeKey(name: String), git(Item), terminal
        case backup, verify

        var id: String {
            switch self {
            case .add: "add"
            case .edit: "edit"
            case .delete: "delete"
            case .openPlain: "openPlain"
            case .restore: "restore"
            case .rule: "rule"
            case .makeKey: "makeKey"
            case .git: "git"
            case .terminal: "terminal"
            case .backup: "backup"
            case .verify: "verify"
            }
        }
    }

    let model: AppModel
    var sheet: Sheet?
    /// The search field has the keyboard, where ⌘⌫ clears the line.
    var typing = false
    private(set) var searches = 0

    init(_ model: AppModel) { self.model = model }

    /// Nothing else may be asked for meanwhile.
    var busy: Bool { sheet != nil || model.asking.waiting }
    var item: Item? { busy ? nil : model.selected.flatMap { $0.damaged ? nil : $0 } }
    var canSave: Bool { !busy && !model.stopping && model.readOnly == nil }

    func search() { searches += 1 }
    /// Takes the whole window, and this desk away.
    func begin(_ job: Job.Kind) { if !busy { model.begin(job) } }
    func add(_ name: String = "") { if canSave { sheet = .add(name: name) } }
    func edit() { if canSave, let item { sheet = .edit(item) } }
    func delete() { if canSave, let item = model.selected { sheet = .delete(item) } }

    func doMain() {
        if model.main == .copyPublicKey { copyPublicKey() } else if !busy { Task { await model.doMain() } }
    }
    func copy(_ part: SecretPart) { if !busy { Task { await model.copyAsked(part) } } }
    func copyMainSecret() { if let part = model.mainSecret { copy(part) } }
    func copyCode() { if !busy { Task { await model.copyCodeAsked() } } }
    func show(_ part: SecretPart) {
        if model.revealed[part] != nil { model.hide(part) } else if !busy { Task { await model.showAsked(part) } }
    }
    func toggleMainSecret() { if let part = model.mainSecret { show(part) } }
    func showCode() { if model.code != nil { model.hideCode() } else if !busy { Task { await model.showCodeAsked() } } }

    func copyUsername() {
        guard let name = item?.username, !name.isEmpty else { return }
        put(name, as: "ユーザー名")
    }
    func copyPublicKey() { if let key = item?.publicKey { put(key, as: "公開鍵") } }
    /// For what is no secret. The page tells it.
    func put(_ text: String, as name: String) {
        guard !busy else { return }
        Clip.put(text)
        model.plainCopied(name)
    }

    /// One for git is enough, and only a login or a token can be sent to a server.
    func mayAddRule(to item: Item) -> Bool {
        switch item.kind {
        case .sshKey: item.publicKey != nil && item.rules.isEmpty
        case .login, .token: item.hasSecret && item.rules.count < Rule.most
        case .note: false
        }
    }
    func addRule() { if canSave, let item, mayAddRule(to: item) { sheet = .rule(item, nil) } }
    func change(_ rule: Rule) { if canSave, let item { sheet = .rule(item, rule) } }
    func stop(_ rule: Rule) { if canSave, let item { Task { await model.stopAsked(rule, of: item) } } }
    /// Also in place of the sheet for a new item.
    func makeKey(_ name: String = "") { if model.readOnly == nil, !model.asking.waiting { sheet = .makeKey(name: name) } }
    func explainGit() { if let item, item.publicKey != nil { sheet = .git(item) } }
    func explainTerminal() { if !busy { sheet = .terminal } }
    func open(_ site: Site?) {
        guard !busy, let site, let link = site.link else { return }
        if site.isEncrypted { NSWorkspace.shared.open(link) } else { sheet = .openPlain(link) }
    }
}

extension FocusedValues { @Entry var desk: Desk? }

/// Everything on the page and in the toolbar, with the same names.
struct VaultCommands: Commands {
    let model: AppModel
    let setup: AgentSetup
    let openSettings: (SettingsTab) -> Void
    @FocusedValue(\.desk) private var desk
    @AppStorage(FirstSteps.key) private var list = FirstSteps()

    var body: some Commands {
        let item = desk?.item
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .appTermination) {
            if model.phase == .open {
                Button("Gluonを終了（ロックしません）") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
                Button("ロックして終了") {
                    Task {
                        await model.locked()
                        NSApplication.shared.terminate(nil)
                    }
                }
            } else {
                Button("Gluonを終了") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
        }
        CommandMenu("項目") {
            Button("検索") { desk?.search() }.keyboardShortcut("f").disabled(desk == nil || desk?.sheet != nil)
            Divider()
            Button("\(mainName)をコピー") { desk?.copyMainSecret() }.keyboardShortcut("c", modifiers: [.command, .shift]).disabled(item == nil || model.mainSecret == nil)
            Button("コードをコピー") { desk?.copyCode() }.keyboardShortcut("c", modifiers: [.command, .option]).disabled(item?.hasCode != true)
            Button("ユーザー名をコピー") { desk?.copyUsername() }.keyboardShortcut("u", modifiers: [.command, .shift]).disabled(item?.username.isEmpty != false)
            Button("公開鍵をコピー") { desk?.copyPublicKey() }.disabled(item?.publicKey == nil)
            Button("\(mainName)を\(shown ? "隠す" : "表示")") { desk?.toggleMainSecret() }.keyboardShortcut("r").disabled(item == nil || model.mainSecret == nil)
            Button("サイトを開く") { desk?.open(item?.sites.first) }.keyboardShortcut("o").disabled(item?.sites.first?.link == nil)
            Divider()
            Button("項目を追加…") { desk?.add() }.keyboardShortcut("n").disabled(desk?.canSave != true)
            Button("編集…") { desk?.edit() }.keyboardShortcut("e").disabled(desk?.canSave != true || item == nil)
            Divider()
            Button("Git用のSSH鍵を作る…") { desk?.makeKey() }.disabled(desk?.canSave != true)
            Button("自動で使うルールを作る…") { desk?.addRule() }.disabled(desk?.canSave != true || item.map { desk?.mayAddRule(to: $0) } != true)
            Button("Gitの設定の手順…") { desk?.explainGit() }.disabled(item?.publicKey == nil)
            Divider()
            Button("この項目を削除…") { desk?.delete() }.keyboardShortcut(.delete).disabled(desk?.canSave != true || model.selected == nil || desk?.typing == true)
        }
        CommandMenu("保管庫") {
            Button("今すぐロック") { model.lock() }
                .keyboardShortcut("l")
                // In every phase with a vault: locking twice does no harm, but one that nobody can lock would.
                .disabled(setup.step != .ready || !model.canLock)
            Divider()
            CareItems(desk: desk)
            Divider()
            Button("はじめにしておくこと") { showFirstSteps() }.disabled(desk?.busy ?? true)
            Button("自動バックアップ…") { openSettings(.backups) }
            Button("ブラウザで使う…") { openSettings(.browsers) }
            Button("ターミナルとAIで使う…") { desk?.explainTerminal() }.disabled(desk?.busy ?? true)
            Button("使用の記録…") { openSettings(.activity) }
        }
    }

    private func showFirstSteps() {
        list.isHidden = false
        (model.search, model.selection) = ("", nil)
    }
    private var mainName: String {
        guard let part = model.mainSecret, let item = model.selected else { return "パスワード" }
        return item.name(of: part)
    }
    private var shown: Bool { model.mainSecret.map { model.revealed[$0] != nil } ?? false }
}

/// The long jobs, in the toolbar and in the menu bar.
struct CareItems: View {
    let desk: Desk?
    var body: some View {
        Group {
            Button("1Passwordから取り込む…") { desk?.begin(.importing) }
            Button("バックアップを作る…") { desk?.sheet = .backup }
            Button("バックアップを確かめる…") { desk?.sheet = .verify }
            Button("バックアップから復元…") { desk?.sheet = .restore }
            Button("復旧コードを作る…") { desk?.begin(.recovery) }
            Button("パスワードと鍵を入れ替える…") { desk?.begin(.rotation) }
        }
        .disabled(desk?.busy ?? true)
    }
}
