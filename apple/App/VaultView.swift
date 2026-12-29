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
        .sheet(item: $desk.sheet) { sheet($0).guarded() }
    }

    @ToolbarContentBuilder private var tools: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("項目を追加", systemImage: "plus") { desk.add() }.disabled(!desk.canSave).help(model.readOnly ?? "項目を追加（⌘N）")
            Button("編集", systemImage: "pencil") { desk.edit() }.labelStyle(.titleAndIcon)
                .disabled(!desk.canSave || desk.item == nil).help(model.readOnly ?? "編集（⌘E）")
            Menu("そのほかの操作", systemImage: "ellipsis") {
                Button("Git用のSSH鍵を作る…") { desk.makeKey() }.disabled(!desk.canSave)
                Button("ターミナルとAIで使う…") { desk.explainTerminal() }.disabled(desk.busy)
                Divider()
                Button("この項目を削除…", role: .destructive) { desk.delete() }.disabled(!desk.canSave || model.selected == nil)
                Divider()
                CareItems(desk: desk)
            }
            .menuIndicator(.hidden).help("そのほかの操作")
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItem(placement: .primaryAction) {
            Button("ロック", systemImage: "lock") { model.lock() }.labelStyle(.titleAndIcon).help("今すぐロック（⌘L）")
        }
    }

    /// The most serious first.
    @ViewBuilder private var banners: some View {
        StatusBanner(model: model, desk: desk, read: $read)
        NoticeBanner(model: model)
        if let file = model.savedCode {
            Banner(symbol: "doc.badge.ellipsis", text: "復旧コードを「\(file.lastPathComponent.visible)」に保存しました。印刷するかUSBメモリに移してから、このMacのファイルは消してください。", warns: false) {
                Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                Button("済みました") { model.savedCode = nil }
            }
        }
        if model.openedByCode {
            Banner(symbol: "info.circle", text: "復旧コードで開きました。パスワードを忘れたなら、新しいものに替えてください。", warns: false) { Button("入れ替える…") { desk.begin(.rotation) }.disabled(desk.busy) }
        }
        if let b = model.backups, b.needsAttention {
            Banner(symbol: "externaldrive.badge.exclamationmark", text: "自動バックアップを作れていません。\(b.last.map { "最後に作ったのは\(StoppedPage.day($0))です。" } ?? "まだ1つもありません。")") { Button("設定を見る…") { openSettings(.backups) } }
        }
    }

    @ViewBuilder private var page: some View {
        if let item = model.selected {
            if item.damaged { DamagedPage(model: model, desk: desk) } else { ItemPage(model: model, desk: desk, item: item).id(item.id) }
        } else if !list.isHidden, model.search.isEmpty {
            FirstStepsPage(model: model, desk: desk, list: $list, openSettings: openSettings)
        } else if model.items.isEmpty {
            Nothing("tray", "まだ何もありません", "項目を1つ入れると、ここに出ます") {
                MainButton("最初の項目を追加", "plus", key: "⌘N") { desk.add() }.disabled(!desk.canSave)
                TextButton("1Passwordから取り込む…") { desk.begin(.importing) }
            }
        } else if model.shown.isEmpty {
            Nothing("magnifyingglass", "「\(model.search.visible.short(20))」は見つかりません", "名前、ユーザー名、サイト、種類から探しました") {
                MainButton("検索を消す", key: "esc") { model.search = "" }
                TextButton("「\(model.search.visible.short(12))」を追加…") { desk.add(model.search) }.disabled(!desk.canSave)
            }
        } else {
            Nothing("key", "探したい名前を入力してください", "↑↓で選び、↩でコピーします")
        }
    }

    @ViewBuilder private func sheet(_ s: Desk.Sheet) -> some View {
        switch s {
        case .add(let name): EditorSheet(model: model, name: name) { desk.makeKey($0) }
        case .edit(let item): EditorSheet(model: model, item: item)
        case .delete(let item):
            AskPage(title: item.damaged ? "読めない項目を削除しますか？" : "「\(item.shortName)」を削除しますか？", text: item.lostByDeleting, danger: "削除", safe: "やめる") { Task { await model.deleteAsked(item) } }
        case .openPlain(let link):
            AskPage(title: "このサイトは暗号化されていません。開きますか？", text: link.absoluteString, danger: "開く", dangerous: false, safe: "やめる") { NSWorkspace.shared.open(link) }
        case .restore:
            AskPage(title: "ロックしてから復元します", text: "復元が終わるまで、今の保管庫は変わりません。復元すると、自動で使うルールは全部外れます。続けて使うものは、後でもう一度許します。", danger: "続ける", dangerous: false, safe: "やめる") { model.lockToRestore() }
        case .rule(let item, let rule): RuleSheet(model: model, item: item, rule: rule)
        case .makeKey(let name): MakeKeySheet(model: model, name: name)
        case .git(let item): GitSheet(model: model, item: item)
        case .terminal: TerminalSheet(model: model)
        case .backup: BackupSheet(model: model)
        case .verify: VerifySheet(model: model)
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
                Button("やり直す…") { desk.begin(.rotation) }
                Button("取り消す") {
                    Task {
                        await asking(refused: "取り消しました。何も変えていません") {
                            try await model.cancelRotation()
                            model.notice = "取り消しました。今までのパスワードと復旧コードを使います。途中で作った新しい復旧コードは捨ててください"
                            return nil
                        }
                    }
                }
            }
            .disabled(desk.busy || asking.waiting)
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() }.padding(.horizontal, 24).frame(maxWidth: .infinity, alignment: .leading) }
        case .unconfirmed:
            Banner(symbol: "exclamationmark.triangle", text: model.readOnly ?? "") { Button("ロックして開き直す") { model.lock() } }
        case .replaced:
            if !read { Banner(symbol: "checkmark", text: "途中だった鍵の入れ替えを終えました。これからは、新しいパスワードと新しい復旧コードを使います。", warns: false) { Button("閉じる") { read = true } } }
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
            Text(model.search.isEmpty ? "\(model.items.count)件" : "\(model.items.count)件のうち\(shown.count)件").monospacedDigit()
                .styled(.callout).foregroundStyle(Color.soft).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).frame(height: 30 * zoom)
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
            .accessibilityElement(children: .contain).accessibilityLabel("項目")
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
        announce(model.selected.map { "\(model.shown.count)件。\($0.spoken)" } ?? "見つかりません")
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
                Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.soft) }.buttonStyle(.plain).accessibilityLabel("検索を消す")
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
                    Text("はじめにしておくこと")
                    Spacer()
                    Text("残り\(list.left(model).count)").monospacedDigit()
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
                Text("復旧コードがありません。パスワードを忘れると、全部の項目を失います。").styled(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("作る…") { desk.begin(.recovery) }.buttonStyle(FittedButton()).disabled(desk.busy).fixedSize()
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
                    Text("最新かどうか不明")
                    Spacer()
                }
                .styled(.callout).foregroundStyle(Color.soft).padding(.horizontal, 14).frame(height: 32 * zoom).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $explaining, arrowEdge: .top) {
                Text("この保管庫は、前の保管庫かバックアップから移したものです。これが最新かどうかは分かりません。前の復旧コードは使えません。")
                    .styled(.callout).lineSpacing(3).frame(width: 260 * zoom).fixedSize(horizontal: false, vertical: true).padding(16).guarded()
            }
        }
    }
}

private struct ItemRow: View {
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
                    Text(verbatim: item.damaged ? "壊れています" : item.username.isBlank ? item.kind.name : item.username.visible).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if item.hasCode { Image(systemName: "clock").help("ワンタイムコードあり") }
                    if !item.passkeys.isEmpty, !item.onlyPasskey { Image(systemName: "person.badge.key").help("パスキーあり") }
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
        }
    }
}
