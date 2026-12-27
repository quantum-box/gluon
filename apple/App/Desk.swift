import AppKit
import GluonCore
import SwiftUI

/// What stands in front of the open vault. The toolbar, the page and the menus all use it. Goes with the vault.
@MainActor @Observable
final class Desk {
    enum Sheet: Identifiable {
        case add(name: String), edit(Item)
        case delete(Item), openPlain(URL), restore
        case backup, verify

        var id: String {
            switch self {
            case .add: "add"
            case .edit: "edit"
            case .delete: "delete"
            case .openPlain: "openPlain"
            case .restore: "restore"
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
    var canSave: Bool { !busy && model.readOnly == nil }

    func search() { searches += 1 }
    /// Takes the whole window, and this desk away.
    func begin(_ job: Job.Kind) { if !busy { model.begin(job) } }
    func add(_ name: String = "") { if canSave { sheet = .add(name: name) } }
    func edit() { if canSave, let item { sheet = .edit(item) } }
    func delete() { if canSave, let item = model.selected { sheet = .delete(item) } }

    func doMain() { if !busy { Task { await model.doMain() } } }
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
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(name, forType: .string)
        model.usernameCopied()
    }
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
            Button("\(mainName)を\(shown ? "隠す" : "表示")") { desk?.toggleMainSecret() }.keyboardShortcut("r").disabled(item == nil || model.mainSecret == nil)
            Button("サイトを開く") { desk?.open(item?.sites.first) }.keyboardShortcut("o").disabled(item?.sites.first?.link == nil)
            Divider()
            Button("項目を追加…") { desk?.add() }.keyboardShortcut("n").disabled(desk?.canSave != true)
            Button("編集…") { desk?.edit() }.keyboardShortcut("e").disabled(desk?.canSave != true || item == nil)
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
            Button("ブラウザで使う…") { openSettings(.browsers) }
        }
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
