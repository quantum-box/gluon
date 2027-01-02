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
        case share(Item), tags(Item), space(Item)
        /// Nil is a new one.
        case nameSpace(Space?)
        case dropSpace(Space), shareSpace(Space)
        /// Something that is shown already, in letters that can be read from afar.
        case large(SecretPart)
        case made, emptyTrash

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
            case .share: "share"
            case .tags: "tags"
            case .space: "space"
            case .nameSpace: "nameSpace"
            case .dropSpace: "dropSpace"
            case .shareSpace: "shareSpace"
            case .large: "large"
            case .made: "made"
            case .emptyTrash: "emptyTrash"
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
    /// Not what someone else lets the owner only read. The vault would refuse it.
    var canChange: Bool { canSave && model.selected.map(model.sharing.mayChange) ?? true }

    func search() { searches += 1 }
    /// Takes the whole window, and this desk away.
    func begin(_ job: Job.Kind) { if !busy { model.begin(job) } }
    /// Not while only a vault is in view that takes nothing from the owner.
    var canAdd: Bool { if case .space(let s) = model.filter { canSave && model.sharing.takes(s) } else { canSave } }
    func add(_ name: String = "") { if canAdd { sheet = .add(name: name) } }
    func edit() { if canChange, let item { sheet = .edit(item) } }
    /// First into the trash. What is there already, or cannot be read, goes for good.
    func delete() {
        guard canChange, let item = model.selected else { return }
        if item.damaged || item.shelf.trashed != nil { sheet = .delete(item) } else { Task { await model.trashAsked(item) } }
    }
    func putBack() { if canChange, let item, item.shelf.trashed != nil { Task { await model.trashAsked(item) } } }
    func emptyTrash() { if canSave, !model.trash.isEmpty { sheet = .emptyTrash } }
    func duplicate() { if canSave, let item, item.shelf.trashed == nil { Task { await model.duplicateAsked(item) } } }
    /// Asks first, if it is not shown yet.
    func enlarge(_ part: SecretPart) {
        guard !busy else { return }
        Task {
            if model.revealed[part] == nil { await model.showAsked(part) }
            if model.revealed[part] != nil, sheet == nil { sheet = .large(part) }
        }
    }
    func enlargeMainSecret() { if let part = model.mainSecret { enlarge(part) } }
    func showMade() { if !busy { sheet = .made } }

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
        put(name, as: item?.kind.usernameName ?? L("User Name"))
    }
    func copyPublicKey() { if let key = item?.publicKey { put(key, as: L("Public Key")) } }
    /// For what is no secret. The page tells it.
    func put(_ text: String, as name: String) {
        guard !busy else { return }
        Clip.put(text)
        model.plainCopied(name)
    }

    /// One for git is enough, and only a login or a token can be sent to a server.
    func mayAddRule(to item: Item) -> Bool {
        guard !model.sharing.barred.contains(item.id) else { return false }
        return switch item.kind {
        case .sshKey: item.publicKey != nil && item.rules.isEmpty
        case .login, .token: item.hasSecret && item.rules.count < Rule.most
        case .note, .card, .address: false
        }
    }
    func toggleFavorite() { if canSave, let item { Task { await model.arrangeAsked(item) { $0.favorite.toggle() } } } }
    func toggleArchive() { if canSave, let item { Task { await model.archiveAsked(item) } } }
    func editTags() { if canSave, let item { sheet = .tags(item) } }
    /// What is in a vault of someone else stays there.
    var canMove: Bool { canSave && item.map { !Space(id: $0.shelf.space).isTheirs } ?? false }
    func chooseSpace() { if canMove, let item { sheet = .space(item) } }
    /// The vault in view.
    var space: Space? { if case .space(let s) = model.filter { s } else { nil } }
    func newSpace() { if canSave { sheet = .nameSpace(nil) } }
    func renameSpace() { if canSave, let space, !space.isTheirs { sheet = .nameSpace(space) } }
    /// One of someone else only once they have ended it.
    func mayDrop(_ s: Space) -> Bool { !s.isFirst && model.sharing.received(s) == nil }
    func dropSpace() { if canSave, let space, mayDrop(space) { sheet = .dropSpace(space) } }
    /// The first one is where everything goes that nobody has thought about.
    func mayShare(_ s: Space) -> Bool { !s.isFirst && !s.isTheirs && model.sync?.situation == .on }
    func shareSpace() { if canSave, let space, mayShare(space) { sheet = .shareSpace(space) } }
    func forgetEarlier() { if canSave, let item { Task { await model.forgetEarlierAsked(item) } } }
    func share() { if canSave, let item { sheet = .share(item) } }
    /// Asks nothing, but what they have seen they have seen.
    func takeBack(_ s: Sharing.Share) {
        guard canSave, let item else { return }
        let name = model.sharing.person(s.person)?.name.visible ?? L("Unknown")
        Task {
            guard await model.asking.quietly({ [model] in try await model.share(s.item, with: s.person, .none) }) else { return }
            model.asking.say(item.hasSecret ? L("Taken back. “\(name)” may still know it, so change the \(item.kind.secretName.lowercased()) where it is used") : L("Taken back. “\(name)” may still know what was in it"))
        }
    }
    func takeBack(_ w: Sharing.Whole, _ space: Space) {
        guard !model.asking.waiting else { return }
        let name = model.sharing.person(w.person)?.name.visible ?? L("Unknown")
        Task {
            guard await model.asking.quietly({ [model] in try await model.share(space, with: w.person, .none) }) else { return }
            model.asking.say(L("Taken back. “\(name)” may still know what was in it"))
        }
    }
    func follow() {
        guard canSave, let item else { return }
        Task { await model.asking(refused: L("Nothing was changed")) { [model] in
            try await model.follow(item.id)
            return nil
        } }
    }
    func addRule() { if canSave, let item, mayAddRule(to: item) { sheet = .rule(item, nil) } }
    func change(_ rule: Rule) { if canSave, let item { sheet = .rule(item, rule) } }
    func renew(_ rule: Rule) { if canSave, let item { Task { await model.renewAsked(rule, of: item) } } }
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
    var updates: (any Updates)?
    let openSettings: (SettingsTab) -> Void
    @FocusedValue(\.desk) private var desk
    @AppStorage(FirstSteps.key) private var list = FirstSteps()

    var body: some Commands {
        let item = desk?.item
        CommandGroup(replacing: .newItem) {}
        CommandGroup(after: .appInfo) { if let updates { Button(L("Check for Updates…")) { updates.check() } } }
        CommandGroup(replacing: .appTermination) {
            if model.phase == .open {
                Button(L("Quit Gluon (Does Not Lock)")) { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
                Button(L("Lock and Quit")) {
                    Task {
                        await model.locked()
                        NSApplication.shared.terminate(nil)
                    }
                }
            } else {
                Button(L("Quit Gluon")) { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
        }
        CommandMenu(L("Item")) {
            Button(L("Search")) { desk?.search() }.keyboardShortcut("f").disabled(desk == nil || desk?.sheet != nil)
            Divider()
            Button(L("Copy \(mainName)")) { desk?.copyMainSecret() }.keyboardShortcut("c", modifiers: [.command, .shift]).disabled(item == nil || model.mainSecret == nil)
            Button(L("Copy Code")) { desk?.copyCode() }.keyboardShortcut("c", modifiers: [.command, .option]).disabled(item?.hasCode != true)
            Button(L("Copy User Name")) { desk?.copyUsername() }.keyboardShortcut("u", modifiers: [.command, .shift]).disabled(item?.username.isEmpty != false)
            Button(L("Copy Public Key")) { desk?.copyPublicKey() }.disabled(item?.publicKey == nil)
            Button(shown ? L("Hide \(mainName)") : L("Show \(mainName)")) { desk?.toggleMainSecret() }.keyboardShortcut("r").disabled(item == nil || model.mainSecret == nil)
            Button(L("Show \(mainName) in Large Type")) { desk?.enlargeMainSecret() }.keyboardShortcut("l", modifiers: [.command, .option]).disabled(item == nil || model.mainSecret == nil)
            Button(L("Open Site")) { desk?.open(item?.sites.first) }.keyboardShortcut("o").disabled(item?.sites.first?.link == nil)
            Divider()
            Button(L("Add Item…")) { desk?.add() }.keyboardShortcut("n").disabled(desk?.canAdd != true)
            Button(L("Edit…")) { desk?.edit() }.keyboardShortcut("e").disabled(desk?.canChange != true || item == nil)
            Button(L("Duplicate")) { desk?.duplicate() }.keyboardShortcut("d").disabled(desk?.canSave != true || item == nil || item?.shelf.trashed != nil)
            Divider()
            ShelfItems(desk: desk)
            Divider()
            Button(L("Make an SSH Key for Git…")) { desk?.makeKey() }.disabled(desk?.canSave != true)
            Button(L("Make an Automatic Rule…")) { desk?.addRule() }.disabled(desk?.canSave != true || item.map { desk?.mayAddRule(to: $0) } != true)
            Button(L("How to Set Up Git…")) { desk?.explainGit() }.disabled(item?.publicKey == nil)
            Divider()
            Button(Self.delete(model.selected)) { desk?.delete() }.keyboardShortcut(.delete).disabled(desk?.canChange != true || model.selected == nil || desk?.typing == true)
        }
        CommandMenu(L("Vault")) {
            Button(L("Lock Now")) { model.lock() }
                .keyboardShortcut("l")
                // In every phase with a vault: locking twice does no harm, but one that nobody can lock would.
                .disabled(setup.step != .ready || !model.canLock)
            Divider()
            SpaceItems(desk: desk)
            Divider()
            CareItems(desk: desk)
            Divider()
            Button(L("First Steps")) { showFirstSteps() }.disabled(desk?.busy ?? true)
            Button(L("Automatic Backups…")) { openSettings(.backups) }
            Button(L("Use in Browsers…")) { openSettings(.browsers) }
            Button(L("Use in the Terminal and with AI…")) { desk?.explainTerminal() }.disabled(desk?.busy ?? true)
            Button(L("Activity…")) { openSettings(.activity) }
        }
    }

    /// The dots say that it asks first.
    static func delete(_ item: Item?) -> String { item.map { $0.damaged || $0.shelf.trashed != nil } == true ? L("Delete for Good…") : L("Move to the Trash") }

    private func showFirstSteps() {
        list.isHidden = false
        (model.search, model.selection) = ("", nil)
    }
    private var mainName: String {
        guard let part = model.mainSecret, let item = model.selected else { return L("Password") }
        return item.name(of: part)
    }
    private var shown: Bool { model.mainSecret.map { model.revealed[$0] != nil } ?? false }
}

/// How the selected item is kept, in the toolbar and in the menu bar.
struct ShelfItems: View {
    let desk: Desk?
    var body: some View {
        let shelf = desk?.item?.shelf ?? Shelf()
        Group {
            Button(shelf.favorite ? L("Remove from Favorites") : L("Add to Favorites")) { desk?.toggleFavorite() }
            Button(L("Tags…")) { desk?.editTags() }
            Button(L("Move to Another Vault…")) { desk?.chooseSpace() }.disabled(desk?.canMove != true)
            Button(shelf.archived ? L("Take Out of the Archive") : L("Move to the Archive")) { desk?.toggleArchive() }
        }
        .disabled(desk?.canSave != true || desk?.item == nil || shelf.trashed != nil)
        Button(L("Put Back")) { desk?.putBack() }.disabled(desk?.canChange != true || shelf.trashed == nil)
    }
}

/// The vaults that the items are sorted into, in the menu of the list and in the menu bar.
struct SpaceItems: View {
    let desk: Desk?
    var body: some View {
        Group {
            Button(L("New Vault…")) { desk?.newSpace() }
            if let space = desk?.space {
                if desk?.mayShare(space) == true { Button(L("Share “\(space.name.short(24))”…")) { desk?.shareSpace() } }
                if !space.isTheirs { Button(L("Rename “\(space.name.short(24))”…")) { desk?.renameSpace() } }
                if desk?.mayDrop(space) == true { Button(L("Delete “\(space.name.short(24))”…")) { desk?.dropSpace() } }
            }
        }
        .disabled(desk?.canSave != true)
    }
}

/// The long jobs, in the toolbar and in the menu bar.
struct CareItems: View {
    let desk: Desk?
    var body: some View {
        Group {
            Button(L("Import from Another App…")) { desk?.begin(.importing) }
            Button(L("Passwords That Were Made…")) { desk?.showMade() }
            Divider()
            Button(L("Make a Backup…")) { desk?.sheet = .backup }
            Button(L("Check a Backup…")) { desk?.sheet = .verify }
            Button(L("Restore from a Backup…")) { desk?.sheet = .restore }
            Button(L("Make a Recovery Code…")) { desk?.begin(.recovery) }
            Button(L("Replace Password and Keys…")) { desk?.begin(.rotation) }
        }
        .disabled(desk?.busy ?? true)
    }
}
