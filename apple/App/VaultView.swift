import GluonCore
import SwiftUI

/// The open vault: the list, and one item.
struct VaultView: View {
    @Environment(\.zoom) private var zoom
    @Bindable var model: AppModel
    let openSettings: (SettingsTab) -> Void
    @State private var desk: Desk
    @AppStorage(FirstSteps.key) private var list = FirstSteps()
    /// "The keys were replaced" has been read.
    @State private var read = false
    /// Of the list, at the normal text size.
    @State private var width: CGFloat = 260

    init(model: AppModel, openSettings: @escaping (SettingsTab) -> Void = { _ in }) {
        (self.model, self.openSettings) = (model, openSettings)
        _desk = State(initialValue: Desk(model))
    }

    var body: some View {
        let wide: CGFloat = zoom > 1 ? 1.15 : 1
        // No sidebar of the system's: that one reaches up behind the notice, and can be hidden.
        HStack(spacing: 0) {
            ItemList(model: model, desk: desk, list: list).frame(width: width * wide)
            Rectangle().fill(Color.rule).frame(width: 1)
                .overlay {
                    Color.clear.frame(width: 9).contentShape(.rect).pointerStyle(.columnResize)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("window")).onChanged { width = min(max($0.location.x / wide, 240), 300) })
                }
                .zIndex(1).accessibilityHidden(true)
            VStack(spacing: 0) {
                banners
                page.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.page, ignoresSafeAreaEdges: [])
        }
        .coordinateSpace(.named("window"))
        .navigationTitle("Gluon")
        .toolbar { tools }
        .focusedSceneValue(\.desk, desk)
        .task(id: model.items) {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { await model.refreshReviews() }
        }
        .sheet(item: $desk.sheet) { sheet($0).guarded() }
    }

    @ToolbarContentBuilder private var tools: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button(L("Add Item"), systemImage: "plus") { desk.add() }.disabled(!desk.canAdd).help(model.readOnly ?? L("Add Item (⌘N)"))
            Button(L("Edit"), systemImage: "pencil") { desk.edit() }.labelStyle(.titleAndIcon)
                .disabled(!desk.canChange || desk.item == nil).help(model.readOnly ?? L("Edit (⌘E)"))
            Menu(L("More Actions"), systemImage: "ellipsis") {
                Button(L("Make an SSH Key for Git…")) { desk.makeKey() }.disabled(!desk.canSave)
                Button(L("Use in the Terminal and with AI…")) { desk.explainTerminal() }.disabled(desk.busy)
                Divider()
                ShelfItems(desk: desk)
                Divider()
                Button(L("Duplicate")) { desk.duplicate() }.disabled(!desk.canSave || desk.item == nil || desk.item?.shelf.trashed != nil)
                Button(VaultCommands.delete(model.selected), role: .destructive) { desk.delete() }.disabled(!desk.canChange || model.selected == nil)
                Divider()
                CareItems(desk: desk)
            }
            .menuIndicator(.hidden).help(L("More Actions"))
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItem(placement: .primaryAction) {
            Button(L("Lock Gluon"), systemImage: "lock") { model.lock() }.labelStyle(.titleAndIcon).help(L("Lock Now (⌘L)"))
        }
    }

    /// The most serious first.
    @ViewBuilder private var banners: some View {
        StatusBanner(model: model, desk: desk, read: $read)
        NoticeBanner(model: model)
        if let file = model.savedCode {
            Banner(symbol: "doc.badge.ellipsis", text: L("The recovery code was saved in “\(file.lastPathComponent.visible)”. Print it or move it to a USB drive, and then delete the file from this Mac."), warns: false) {
                Button(L("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                Button(L("I Did It")) { model.savedCode = nil }
            }
        }
        if model.openedByCode {
            Banner(symbol: "info.circle", text: L("You opened the vault with your recovery code. If you forgot your password, please choose a new one."), warns: false) { Button(L("Replace…")) { desk.begin(.rotation) }.disabled(desk.busy) }
        }
        if let b = model.backups, b.needsAttention {
            Banner(symbol: "externaldrive.badge.exclamationmark", text: sentences(L("Automatic backups cannot be made."), b.last.map { L("The last one was made on \(StoppedPage.day($0)).") } ?? L("There is none yet."))) { Button(L("Open Settings…")) { openSettings(.backups) } }
        }
    }

    @ViewBuilder private var page: some View {
        if let item = model.selected {
            if item.damaged { DamagedPage(model: model, desk: desk) } else { ItemPage(model: model, desk: desk, item: item).id(item.id) }
        } else if !list.isHidden, model.search.isEmpty {
            FirstStepsPage(model: model, desk: desk, list: $list, openSettings: openSettings)
        } else if model.items.isEmpty {
            Nothing("tray", L("There is nothing here yet"), L("Items that you add appear here")) {
                MainButton(L("Add Your First Item"), "plus", key: "⌘N") { desk.add() }.disabled(!desk.canAdd)
                TextButton(L("Import from Another App…")) { desk.begin(.importing) }
            }
        } else if model.shown.isEmpty, model.search.isEmpty {
            Nothing("tray", L("There is nothing in “\(model.filter.name.short(20))”"), L("Your other items are still there")) { MainButton(L("Show All Items")) { model.filter = .all } }
        } else if model.shown.isEmpty {
            Nothing("magnifyingglass", L("“\(model.search.visible.short(20))” was not found"), L("Searched in names, user names, sites and kinds")) {
                MainButton(L("Clear Search"), key: "esc") { model.search = "" }
                TextButton(L("Add “\(model.search.visible.short(12))”…")) { desk.add(model.search) }.disabled(!desk.canAdd)
            }
        } else {
            Nothing("key", L("Type the name you are looking for"), L("Choose with ↑↓, copy with ↩"))
        }
    }

    @ViewBuilder private func sheet(_ s: Desk.Sheet) -> some View {
        switch s {
        case .add(let name): EditorSheet(model: model, name: name) { desk.makeKey($0) }
        case .edit(let item): EditorSheet(model: model, item: item)
        case .delete(let item):
            AskPage(title: item.damaged ? L("Delete the item that cannot be read?") : L("Delete “\(item.shortName)”?"), text: sentences(item.lostByDeleting, model.sharing.given(item.id).isEmpty ? "" : L("It also disappears for the people you share it with."), model.sharing.received(item.id) == nil ? "" : L("The person who shares it keeps it.")), danger: L("Delete for Good"), safe: L("Cancel")) { Task { await model.deleteAsked(item) } }
        case .openPlain(let link):
            AskPage(title: L("This site is not encrypted. Open it?"), text: link.absoluteString, danger: L("Open Anyway"), dangerous: false, safe: L("Cancel")) { NSWorkspace.shared.open(link) }
        case .restore:
            AskPage(title: L("Gluon locks before it restores"), text: L("Your current vault does not change until the backup is restored. Restoring removes all automatic rules. Later, allow again the ones that you want to go on using."), danger: L("Continue"), dangerous: false, safe: L("Cancel")) { model.lockToRestore() }
        case .rule(let item, let rule): RuleSheet(model: model, item: item, rule: rule)
        case .makeKey(let name): MakeKeySheet(model: model, name: name)
        case .git(let item): GitSheet(model: model, item: item)
        case .terminal: TerminalSheet(model: model).quittable()
        case .backup: BackupSheet(model: model)
        case .verify: VerifySheet(model: model)
        case .tags(let item): TagSheet(model: model, item: item)
        case .space(let item): SpaceSheet(model: model, item: item)
        case .nameSpace(let space): SpaceNameSheet(model: model, space: space)
        case .dropSpace(let space): DropSpaceSheet(model: model, space: space)
        case .shareSpace(let space): ShareSpaceSheet(model: model, desk: desk, space: space) { openSettings(.devices) }
        case .large(let part): LargeSheet(model: model, part: part)
        case .made: MadeSheet(model: model)
        case .emptyTrash:
            AskPage(title: L("Delete everything in the trash?"), text: L("This deletes \(model.trash.count) items for good, with everything that is in them. This cannot be undone. Your accounts at the sites are not deleted."), danger: L("Empty the Trash"), safe: L("Cancel")) { Task { await model.emptyTrashAsked() } }
        case .share(let item): ShareSheet(model: model, item: item) { openSettings(.devices) }
        }
    }
}

private struct StatusBanner: View {
    let model: AppModel
    let desk: Desk
    @Binding var read: Bool
    @State private var asking: Asking

    init(model: AppModel, desk: Desk, read: Binding<Bool>) {
        (self.model, self.desk) = (model, desk)
        _read = read
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        switch model.status {
        case .normal: EmptyView()
        case .interrupted:
            Banner(symbol: "exclamationmark.triangle", text: model.readOnly ?? "") {
                Button(L("Start It Again…")) { desk.begin(.rotation) }
                Button(L("Undo It")) {
                    Task {
                        await asking(refused: L("Canceled. Nothing was changed")) {
                            try await model.cancelRotation()
                            model.notice = L("Undone. Use your current password and recovery code. Throw away the new recovery code from that time")
                            return nil
                        }
                    }
                }
            }
            .disabled(desk.busy || asking.waiting)
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() }.padding(.horizontal, 24).frame(maxWidth: .infinity, alignment: .leading) }
        case .unconfirmed:
            Banner(symbol: "exclamationmark.triangle", text: model.readOnly ?? "") { Button(L("Lock and Open Again")) { model.lock() } }
        case .replaced:
            if !read { Banner(symbol: "checkmark", text: L("The change of keys that had stopped halfway is now finished. From now on, use your new password and new recovery code."), warns: false) { Button(L("Close")) { read = true } } }
        }
    }
}

// MARK: The list

/// Not a `List`: that one draws the selected row grey while the search field has the keyboard, which it nearly
/// always has here.
private struct ItemList: View {
    @Environment(\.zoom) private var zoom
    @Bindable var model: AppModel
    @Bindable var desk: Desk
    let list: FirstSteps
    @FocusState private var focused: Bool
    @State private var explaining = false

    var body: some View {
        let shown = model.shown
        VStack(spacing: 0) {
            search.padding(.horizontal, 12).padding(.top, 10)
            HStack(spacing: 8) {
                FilterMenu(model: model, desk: desk)
                Spacer(minLength: 0)
                if model.filter == .trash, !model.trash.isEmpty { TextButton(L("Empty…")) { desk.emptyTrash() }.disabled(!desk.canSave).accessibilityLabel(L("Empty the Trash")) }
                Text(model.search.isEmpty ? L("\(model.listed) items") : L("\(shown.count) of \(model.listed) found")).monospacedDigit().foregroundStyle(Color.soft).fixedSize()
            }
            .styled(.callout).padding(.horizontal, 14).frame(height: 30 * zoom)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(shown) { item in
                            ItemRow(item: item, on: item.id == model.selection)
                                .onTapGesture { (model.selection, focused) = (item.id, true) }
                                .accessibilityAction { model.selection = item.id }
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 8)
                }
                .onChange(of: model.selection) { if let id = model.selection { reader.scrollTo(id) } }
            }
            .focusable(!shown.isEmpty).focused($focused).focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) {
                model.move(by: $0.key == .upArrow ? -1 : 1)
                return .handled
            }
            .onKeyPress(.return, phases: .down) { _ in
                desk.doMain()
                return .handled
            }
            .onKeyPress(.escape, phases: .down) { _ in
                cancel()
                return .handled
            }
            .overlay { if focused { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.mark, lineWidth: 2).padding(.horizontal, 4).padding(.bottom, 4).allowsHitTesting(false).accessibilityHidden(true) } }
            .accessibilityElement(children: .contain).accessibilityLabel(L("Item"))
            if !list.isHidden, model.selection != nil || !model.search.isEmpty { toFirstSteps }
            if model.lacksCode { noCode }
            if let origin = model.origin, origin != .matchesKnown { footer }
        }
        .background(Color.page, ignoresSafeAreaEdges: [])
        .task(id: model.search) { await tellWhatWasFound() }
    }

    /// The keyboard stays in the search field, so nothing else would tell VoiceOver which item Return copies.
    private func moved(_ step: Int) {
        model.move(by: step)
        if let item = model.selected { announce(item.spoken) }
    }
    private func tellWhatWasFound() async {
        guard !model.search.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(700))
        guard !Task.isCancelled else { return }
        announce(model.selected.map { L("\(model.shown.count) items. \($0.spoken)") } ?? L("Not found"))
    }
    private func cancel() { if model.asking.waiting { model.asking.stop() } else { model.search = "" } }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.soft).accessibilityHidden(true)
            SearchField(
                text: $model.search, size: 13 * zoom, calls: desk.searches, focused: { desk.typing = $0 },
                move: moved, submit: { desk.doMain() }, cancel: cancel)
            if model.search.isEmpty {
                if !desk.typing { Text("⌘F").styled(.callout).foregroundStyle(Color.soft).accessibilityHidden(true) }
            } else {
                Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.soft) }.buttonStyle(.plain).accessibilityLabel(L("Clear Search"))
            }
        }
        .padding(.horizontal, 8).frame(height: 28 * zoom).background(.primary.opacity(0.06), in: .rect(cornerRadius: 7))
        .overlay { if desk.typing { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.mark, lineWidth: 2) } }
    }

    private var toFirstSteps: some View {
        VStack(spacing: 0) {
            Hairline()
            Button { (model.search, model.selection) = ("", nil) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                    Text(L("First Steps"))
                    Spacer()
                    Text(L("\(list.left(model).count) left")).monospacedDigit()
                }
                .styled(.callout).foregroundStyle(Color.soft).padding(.horizontal, 14).frame(height: 32 * zoom).contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    /// Stays until there is one.
    private var noCode: some View {
        VStack(spacing: 0) {
            Hairline()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L("There is no recovery code. If you forget your password, you lose all of your items.")).styled(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(L("Make One…")) { desk.begin(.recovery) }.buttonStyle(FittedButton()).disabled(desk.busy).fixedSize()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Hairline()
            Button { explaining = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.circle")
                    Text(L("May not be the latest"))
                    Spacer()
                }
                .styled(.callout).foregroundStyle(Color.soft).padding(.horizontal, 14).frame(height: 32 * zoom).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $explaining, arrowEdge: .top) {
                Text(L("This vault was moved from an earlier vault or a backup. It is not known whether this is the latest state. The earlier recovery code does not work."))
                    .styled(.callout).lineSpacing(3).frame(width: 260 * zoom).fixedSize(horizontal: false, vertical: true).padding(16).guarded()
            }
        }
    }
}

struct ItemRow: View {
    @Environment(\.zoom) private var zoom
    let item: Item
    let on: Bool

    var body: some View {
        let quiet = on ? Color.white : item.damaged ? .warn : .soft
        HStack(spacing: 10) {
            Image(systemName: item.symbol).font(.system(size: 14 * zoom)).foregroundStyle(quiet).frame(width: 20 * zoom)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.name).lineLimit(1)
                HStack(spacing: 5) {
                    Text(verbatim: item.damaged ? L("Damaged") : item.username.isBlank ? item.kind.name : item.username.visible).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if item.shelf.favorite { Image(systemName: "star.fill").help(L("Favorite")) }
                    if item.hasCode { Image(systemName: "clock").help(L("Has a one-time code")) }
                    if !item.passkeys.isEmpty, !item.onlyPasskey { Image(systemName: "person.badge.key").help(L("Has a passkey")) }
                }
                .styled(.small).foregroundStyle(quiet)
            }
        }
        .foregroundStyle(on ? Color.white : .primary).padding(.horizontal, 8).frame(height: 44 * zoom)
        .background(on ? Color.fill : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
        .accessibilityElement(children: .ignore).accessibilityLabel(item.spoken).accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

extension Item {
    var symbol: String {
        if damaged { return "exclamationmark.triangle" }
        return switch kind {
        case .login: onlyPasskey ? "person.badge.key" : "key"
        case .note: "note.text"
        case .token: "chevron.left.forwardslash.chevron.right"
        case .sshKey: "terminal"
        case .card: "creditcard"
        case .address: "house"
        }
    }
}
