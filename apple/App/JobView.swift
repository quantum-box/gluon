import AppKit
import GluonCore
import SwiftUI
import UniformTypeIdentifiers

/// The long jobs that take the whole window. What may happen when is decided in `Job`; this says it.
struct JobView: View {
    @Environment(\.accessibilityReduceMotion) private var still
    let model: AppModel
    @Bindable var job: Job
    let setup: AgentSetup
    @State private var stopping = false
    @State private var chooser = Chooser()
    @State private var passwordShown = true
    @State private var wanted = ""

    var body: some View {
        page.id(job.page).transition(.opacity)
            .animation(still ? nil : .easeInOut(duration: 0.2), value: job.page)
            .navigationTitle(job.kind == .firstRun ? "Gluonの準備" : "Gluon")
            .sheet(isPresented: $stopping) {
                AskPage(title: job.isMade ? "復旧コードを後にしますか？" : "ここでやめますか？", text: job.ifStopped, danger: job.isMade ? "あとで" : "やめる", safe: "続ける") {
                    if job.isMade { job.later() } else { job.stop() }
                }.guarded()
            }
    }

    @ViewBuilder private var page: some View {
        switch job.page {
        case .allow: allow
        case .file: if job.kind == .importing { export } else { backup }
        case .credential: credential
        case .found: if job.kind == .importing { preview } else if job.kind == .rescue { readable } else { checked }
        case .password: password
        case .save: save
        case .last: last
        case .done: done
        }
    }

    // MARK: What is the same everywhere

    private var name: String {
        switch job.kind {
        case .firstRun: "はじめての準備"
        case .recovery: "復旧コードを作る"
        case .rotation: "鍵の入れ替え"
        case .importing: "1Passwordから取り込む"
        case .rescue: "新しい保管庫に移す"
        case .restore: "バックアップから復元"
        case .startOver: "新しく始める"
        case .backup, .verify: "" // sheets
        }
    }
    private var steps: [String] {
        switch job.kind {
        case .firstRun: (job.page == .allow ? ["常駐を許可する"] : []) + ["パスワードを決める", "復旧コードを保存"]
        case .recovery: ["今のパスワード", "復旧コードを保存"]
        case .rotation: [job.entry.usesCode ? "今の復旧コード" : "今のパスワード", "新しいパスワード", "復旧コードを保存", "入れ替える"]
        case .importing: ["ファイルを選ぶ", "取り込む項目を選ぶ", "ファイルを消す"]
        case .rescue: ["中身を調べる", "結果を確かめる", "新しいパスワード", "復旧コードを保存"]
        case .restore: ["ファイルを選ぶ", "中身を確かめる", "新しいパスワード", "復旧コードを保存"]
        case .startOver: ["新しいパスワード", "復旧コードを保存"]
        case .backup, .verify: []
        }
    }
    private var now: Int {
        switch (job.kind, job.page) {
        case (.importing, .done): 2 // something is still to be done there
        case (.rescue, .done), (.restore, .done): job.counts ? steps.count : 3 // the code may have been put off
        case (_, .done): steps.count
        case (.rotation, .password), (.importing, .found), (.rescue, .found), (.restore, .found), (.recovery, .save), (.firstRun, .save), (.startOver, .save): 1
        case (.rotation, .save), (.rescue, .password), (.restore, .password): 2
        case (_, .last), (_, .save): 3
        default: 0
        }
    }

    private func step(
        _ title: String, _ detail: String = "", stop: String?, @ViewBuilder _ content: () -> some View, @ViewBuilder buttons: () -> some View
    ) -> some View {
        StepWindow(job: name, steps: steps, now: now, title: title, detail: detail, stop: stop, asking: job.asking, content: content, buttons: buttons)
    }
    private func go() { Task { await job.next() } }
    private func quit() { if job.leavesCode { stopping = true } else { job.stop() } }

    /// `types` is for a page with a field: Return belongs to that one, because a key equivalent could run
    /// before the input method. `final` steps have no Return at all.
    private func main(_ title: String, _ symbol: String? = nil, types: Bool = false, final: Bool = false, _ act: (() -> Void)? = nil) -> some View {
        MainButton(title, symbol, key: final ? nil : "↩", busy: job.busy, action: act ?? go)
            // One that is off and has a key would turn grey.
            .keyboardShortcut(types || final || !job.ready ? nil : .defaultAction)
            .disabled(!job.ready)
    }
    private var quitButton: some View { SideButton("やめる", key: "esc", action: quit).keyboardShortcut(.cancelAction).disabled(job.working) }
    /// Beside the one way back.
    private var quitBeside: some View { TextButton("やめる", action: quit).keyboardShortcut(.cancelAction).disabled(job.working) }
    private var back: some View { SideButton("戻る") { job.back() }.disabled(job.working) }
    @ViewBuilder private var problem: some View { if let p = job.problem { Problem(p) } }

    // MARK: Before

    @ViewBuilder private var allow: some View {
        let misplaced = setup.step == .misplaced
        step("Gluonの常駐を許可する", "画面を閉じた後も保管庫を預かり、Touch IDとブラウザでの入力を受け持つ部分です。Macの設定で一度だけ許可します。", stop: "まだ何も作っていません。許可した後に続けられます。") {
            if misplaced {
                Problem("Gluonの場所を変えてください", "Gluonを「アプリケーション」フォルダに移してから、開き直してください", color: .warn)
            } else {
                VStack(spacing: 0) {
                    Hairline()
                    FieldRow("開く場所") { Text("システム設定 → 一般 → ログイン項目と機能拡張").fixedSize(horizontal: false, vertical: true) }
                    FieldRow("オンにする") { Text(nameInSettings) }
                    FieldRow("今の状態") {
                        if setup.step == .approval {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("許可を待っています。オンになると、自動で次へ進みます").fixedSize(horizontal: false, vertical: true)
                            }
                        } else { Text("まだ許可していません") }
                    }
                }
            }
        } buttons: {
            Spacer()
            if misplaced { main("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) } } else {
                main("システム設定を開く") { Task { await setup.allow() } }
            }
        }
    }

    // MARK: Files and passwords of today

    private var export: some View {
        step("書き出したファイルを選ぶ", "1Passwordで「書き出す」を選び、.1pux の形で保存しておきます。", stop: "何も取り込みません。") {
            VStack(alignment: .leading, spacing: 18) {
                if let b = job.blocked { Problem(b) }
                Problem("このファイルは暗号化されていません", "このファイルを開ける人は、パスワードを全部読めます。取り込んだ後に、必ず消してください。最後の手順で案内します。", color: .warn)
                problem
            }
        } buttons: {
            quitButton
            Spacer()
            main("ファイルを選ぶ…") {
                Task { if let f = await chooser.file([UTType(filenameExtension: "1pux") ?? .data]) { await job.readExport(f) } }
            }
            .disabled(chooser.isOpen)
        }
        .onDisappear { chooser.close() }
    }

    private var backup: some View {
        step("バックアップを確かめる", "先に、読めるかどうかだけを確かめます。", stop: "何も変わりません。" + (job.hadVault ? "今の保管庫もそのままです。" : "")) {
            BackupSource(job: job, submit: go)
        } buttons: { quitButton; Spacer(); main("確かめる", types: true) }
    }

    @ViewBuilder private var credential: some View {
        let field = EntryField("今のマスターパスワード", $job.entry, problem: job.blocked ?? job.problem, submit: go).disabled(job.busy)
        if job.kind == .rotation {
            step("パスワードと鍵を入れ替える", "パスワードを忘れたときと、パスワードか復旧コードを誰かに見られたかもしれないときに使います。最後の「入れ替える」を押すまで、何も変わりません。", stop: "何も変わりません。") {
                VStack(alignment: .leading, spacing: 18) {
                    if job.repeats { Problem("前の入れ替えは、途中で止まっています", "はじめからやり直します。途中で作った新しい復旧コードは捨ててください。", color: .warn) }
                    field
                    Facts([
                        ("新しくなる", "マスターパスワード、復旧コード、中身を守る鍵"), ("変わらない", "保存した項目。サイトごとのパスワードもそのままです。"),
                        ("残る危険", "前に作ったバックアップは、昔のパスワードで開けます。どうするかは、終わった後に案内します。"),
                    ])
                }
            } buttons: { quitButton; Spacer(); main("次へ", types: true) }
        } else {
            step("復旧コードを作る", "マスターパスワードを忘れたときに、保管庫を開けるコードです。まず、今のパスワードを確かめます。", stop: "何も変わりません。") { field } buttons: { quitButton; Spacer(); main("次へ", types: true) }
        }
    }

    // MARK: What was found

    private func number(_ n: Int, _ unit: String = "件") -> some View { Text("\(n)\(unit)").styled(.number, .medium) }
    private func noted(_ text: String, _ help: String) -> some View {
        VStack(alignment: .leading, spacing: 3) { Text(text).fixedSize(horizontal: false, vertical: true); Text(help).help() }
    }

    private var readable: some View {
        step("\(job.found?.items ?? 0)件を移せます", "読めた項目だけを、新しい鍵の保管庫に入れます。", stop: "何も変わりません。元の保管庫はそのまま残ります。") {
            VStack(spacing: 0) {
                Hairline()
                FieldRow("移す") { number(job.found?.items ?? 0) }
                if let lost = job.found?.lost, lost > 0 {
                    FieldRow("移せない") {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            number(lost).fixedSize()
                            Label("壊れていて読めません。元のファイルには残ります", systemImage: "exclamationmark.triangle").styled(.callout).foregroundStyle(Color.warn).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                // It starts again after a restore. None at all says nothing about the age, and would only frighten.
                if let n = job.found?.changes, n > 0 {
                    FieldRow("変更の回数") {
                        VStack(alignment: .leading, spacing: 3) { number(n, "回"); Text("今までに保存した回数です。心当たりより少なければ、古い保管庫かもしれません。").help() }
                    }
                }
                FieldRow("最新かどうか") { noted("確認できません", "パスワードを変えた後なのに、昔の方で開いたなら、これは昔の保管庫です。") }
                rulesGo
                FieldRow("復旧コード", last: true) { Text("前のものは、新しい保管庫では使えません。移した後に作り直せます。").fixedSize(horizontal: false, vertical: true) }
            }
        } buttons: { quitButton; Spacer(); main("新しいパスワードを決める") }
    }

    private var rulesGo: some View {
        FieldRow("ルール") { Text("自動で使うルールは、全部外れます。続けて使うものは、後でもう一度許します。").fixedSize(horizontal: false, vertical: true) }
    }

    private var checked: some View {
        step("\(job.report?.items ?? 0)件を読めました", stop: "何も変わりません。" + (job.hadVault ? "今の保管庫もそのままです。" : "")) {
            VStack(spacing: 0) {
                Hairline()
                FieldRow("ファイル") { Stored(job.file?.lastPathComponent.visible ?? "") }
                FieldRow("最新かどうか") { Text("分かりません") }
                rulesGo
                FieldRow("入らないもの", last: !job.hadVault) { Text("このバックアップを作った後に、足した項目と変えた内容").fixedSize(horizontal: false, vertical: true) }
                if job.hadVault { FieldRow("今の保管庫", last: true) { Text("復元すると、アプリからは開けなくなります。ファイルは消しません。").fixedSize(horizontal: false, vertical: true) } }
            }
        } buttons: { quitButton; Spacer(); main("新しいパスワードを決める") }
    }

    private var preview: some View {
        let p = job.preview, left = p?.left ?? []
        let kept = left.filter(\.isKept), lost = left.filter { !$0.isKept }
        let none = p?.items.isEmpty != false
        return step(none ? "取り込める項目がありません" : "取り込む項目を選ぶ", none ? "1Passwordの中身は変わりません。" : "選んだものだけが入ります。1Passwordの中身は変わりません。前にも取り込んだものを選ぶと、2つになります。", stop: (job.hasTried ? "もう入っているかもしれません。やめたら、一度ロックして開き直し、中身を見てください。" : "何も取り込みません。") + "書き出したファイルは残っているので、消してください。") {
            VStack(alignment: .leading, spacing: 14) {
                if let p, !none {
                    Problem("全部は入れないでください", "Gluonは、まだ専門家の確認を受けていません。もれても替えられるものだけを選び、1Passwordの方も残してください。", color: .warn)
                    ImportList(items: p.items, chosen: Binding { job.chosen } set: { job.pick($0) }, wanted: $wanted).disabled(job.working || job.hasTried)
                }
                if job.hasTried { Text("入ったかどうか分からないので、選び直せません。もう一度押しても、2つになることはありません。").help() }
                VStack(spacing: 0) {
                    Hairline()
                    if !kept.isEmpty {
                        FieldRow("形を変える") {
                            VStack(alignment: .leading, spacing: 5) { counts(kept); Text("使えない形なので、文字のまま「ほかの欄」に残します").help() }
                        }
                    }
                    FieldRow("取り込めない", last: true) { if lost.isEmpty { Text("ありません") } else { VStack(alignment: .leading, spacing: 5) { counts(lost) } } }
                }
                problem
            }
        } buttons: { quitButton; Spacer(); main(job.chosen.isEmpty ? "選んだ項目を取り込む" : "\(job.chosen.count)件を取り込む", final: true) } // Return belongs to the search
    }
    private func counts(_ all: [ImportPreview.Left]) -> some View {
        ForEach(Array(all.enumerated()), id: \.offset) { _, l in
            HStack { Text(l.name); Spacer(); Text("\(l.count)件").monospacedDigit() }.accessibilityElement(children: .combine)
        }
    }

    // MARK: The new password

    private var password: some View {
        // Where a vault gives way to another one, the last button has no Return.
        let final = job.kind == .startOver || job.kind == .rescue || job.kind == .restore && job.hadVault
        let title = job.kind == .firstRun ? "マスターパスワードを決める" : job.kind == .startOver ? "空の保管庫で新しく始める" : "新しいマスターパスワードを決める"
        return step(title, "Gluonを開くためのパスワードです。毎日使うので、覚えられるものにしてください。Gluonにも、作った人にも、忘れたパスワードは分かりません。", stop: stopAtPassword) {
            VStack(alignment: .leading, spacing: 14) {
                if job.kind == .startOver {
                    Facts([("失うもの", "今までの項目は、1つも入りません。"), ("残るもの", "今までの保管庫のファイルと、それを開けるパスワードと復旧コード。どれも捨てずに取っておいてください。")])
                }
                SecretField(prompt: job.kind == .firstRun ? "マスターパスワード" : "新しいマスターパスワード", text: $job.password, mono: true, shown: $passwordShown, first: true) { if !final { go() } }.disabled(job.working)
                if job.leavesCode { Text("さっき残した新しい復旧コードは、入れ替えた後に使えます。まだ捨てないでください。").help() }
                StrengthLine(strength: job.strength, same: job.isSameAsNow, text: job.password)
                HStack(spacing: 18) {
                    TextButton("6語の案を入れる") {
                        passwordShown = true // nobody can keep what was never seen
                        Task { await job.suggest() }
                    }
                    if job.kind == .firstRun { TextButton("バックアップから復元…") { model.begin(.restore) } }
                }.disabled(job.working)
                problem
            }
        } buttons: {
            if job.kind != .firstRun { quitButton }
            Spacer()
            main(whatPasswordDoes, types: true, final: final)
        }
    }
    private var whatPasswordDoes: String {
        switch job.kind {
        case .firstRun: "保管庫を作る"
        case .startOver: "空の保管庫を作る"
        case .rescue: "\(job.found?.items ?? 0)件を移す"
        case .restore: "\(job.report?.items ?? 0)件を復元する"
        default: "次へ"
        }
    }
    private var stopAtPassword: String? {
        switch job.kind {
        case .firstRun: nil
        case .rotation: "まだ何も変わっていません。今までのパスワードと復旧コードが使えます。"
        default: "何も変わりません。" + (job.hadVault ? "今までの保管庫のファイルは、新しい保管庫を作っても消しません。" : "")
        }
    }

    // MARK: The new recovery code

    private var save: some View {
        let made = job.kind == .firstRun || job.kind == .startOver
        return step(
            made ? "保管庫ができました。次は復旧コードです" : "復旧コードを保存する",
            "マスターパスワードを忘れたときに、保管庫を開ける、ただ1つの方法です。ふだんは使いません。",
            stop: job.kind == .rotation ? "まだ何も変わっていません。今までのパスワードと復旧コードが使えます。"
                : job.kind == .recovery ? "何も変わりません。前の復旧コードがあれば、そのまま使えます。"
                : "保管庫はもう使えます。復旧コードは後からでも作れますが、それまでにパスワードを忘れると、全部の項目を失います。"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if let code = job.shown {
                    PaperGrid(parts: RecoveryPage.groups(of: code), columns: 4, lead: ("VLT1", "ここも書いてください"))
                    Text("左から右へ、番号の順に書きます。間違えずに書けたかは、Gluonには分かりません。1文字ずつ見比べてください。").help()
                } else {
                    Problem("このコードと保管庫の両方を持つ人は、全部を開けます", "保存したら、印刷するかUSBメモリに移して、このMacからは消してください。鍵のかかる場所に置くのがおすすめです。", color: .warn)
                    if job.kept == .printed { Text("印刷した紙に、コードが最後まで出ているか見てください。出ていれば、下のボタンで登録します。").fixedSize(horizontal: false, vertical: true) }
                    if job.kind == .rotation { Text("今までの復旧コードは、まだ捨てないでください。").help() }
                }
                HStack(spacing: 18) {
                    if job.shown != nil || job.kept == .printed { TextButton("ファイルに保存…", action: saveFile) }
                    TextButton(job.kept == .printed ? "もう一度印刷する…" : "印刷する…") { Task { await job.print(RecoveryPage.print) } }
                    if job.shown == nil { TextButton("画面を見て書き写す") { Task { await job.show() } } } else { TextButton("コードを隠す") { job.hide() } }
                }.disabled(job.working || chooser.isOpen)
                problem
            }
        } buttons: {
            if job.isMade { SideButton("あとで") { if job.leavesCode { stopping = true } else { job.later() } }.disabled(job.working) } else if job.kind == .rotation { back; quitBeside } else { quitButton }
            Spacer()
            if job.shown != nil || job.kept == .printed {
                main(job.kind == .rotation ? "紙に残したので次へ" : "紙に残したので登録", final: true) { Task { await job.isOnPaper() } }
            } else {
                main("復旧コードを保存…") { saveFile() }.disabled(chooser.isOpen)
            }
        }
        .onDisappear { chooser.close() }
    }
    private func saveFile() {
        guard job.ready, !chooser.isOpen else { return }
        Task {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Gluon復旧コード-\(fileTime()).pdf"
            panel.allowedContentTypes = [.pdf]
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            panel.message = "持ち主だけが読めるファイルにします。このMacからは、後で消してください。"
            // Which does nothing after a lock.
            if let place = await chooser.ask(panel) { await job.save(to: place, draw: { RecoveryPage.make($0) }, read: { RecoveryPage.code(in: $0) }) }
        }
    }

    // MARK: The end

    private var last: some View {
        step(
            "入れ替えます", "少し時間がかかります。終わるとロックするので、新しいパスワードで開いてください。",
            stop: job.committing ? nil : "まだ何も変わっていません。今までのパスワードと復旧コードが使えます。"
        ) {
            VStack(alignment: .leading, spacing: 18) {
                Facts([
                    ("使えなくなる", "今までのマスターパスワードと復旧コード"), ("Touch ID", "次に新しいパスワードで開くまで、使えません"),
                    ("前の復旧コード", "新しいパスワードで開いて、新しいバックアップを作り、それが新しいパスワードで開けると確かめるまで、捨てないでください"),
                ])
                if job.committing {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("入れ替えています。Macを閉じないでください").fontWeight(.medium) }
                        .onAppear { announce("入れ替えています。Macを閉じないでください") }
                }
                problem
            }
        } buttons: { back; quitBeside; Spacer(); main("入れ替える", final: true) }
    }

    private var newCode: String {
        guard let kept = job.kept else { return "" }
        return kept == .file ? "保存したファイルを、印刷するかUSBメモリに移してください。移したら、このMacのファイルを消します。" : "紙は、鍵のかかる場所に置いてください。"
    }
    @ViewBuilder private var showFile: some View {
        if let f = model.savedCode { SideButton("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
    }

    @ViewBuilder private var done: some View {
        switch job.kind {
        case .recovery:
            step("復旧コードを登録しました", stop: nil) {
                Facts([
                    ("次にすること", newCode), ("前のコード", "前のコードがあれば、今の保管庫には使えなくなりました。前に作ったバックアップは、自動のものも、前のコードで開けます。"),
                    ("見られたなら", "前のコードを誰かに見られたかもしれないなら、これだけでは足りません。「パスワードと鍵を入れ替える」を使ってください。"),
                ])
            } buttons: { Spacer(); showFile; main("閉じる") { job.stop() } }
        case .importing:
            step("\(job.chosen.count)件を取り込みました", "最後に、書き出したファイルを消します。", stop: "暗号化されていないファイルが残ったままです。") {
                Facts([
                    ("消し方", "Finderでゴミ箱に入れます。次に、ゴミ箱の中のこのファイルを右クリックして「すぐに削除」を選びます。"), ("ファイル", job.file?.lastPathComponent.visible ?? ""),
                    ("ほかの写し", "iCloud Drive、Time Machine、送った先に残っていないかも見てください。Gluonからは分かりません。"),
                ])
            } buttons: {
                TextButton("消したので閉じる") { job.stop() }
                Spacer()
                main("Finderで表示") { if let f = job.file { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
            }
        default:
            let n = job.kind == .rescue ? job.found?.items ?? 0 : job.report?.items ?? 0
            step("\(n)件を\(job.kind == .rescue ? "移し" : "復元し")ました", "これからは、新しいパスワードで開きます。", stop: nil) {
                Facts([
                    ("復旧コード", !job.counts ? "新しい保管庫には、まだありません。パスワードを忘れる前に作ってください。" : "新しいものを登録しました。" + newCode),
                    ("ルール", "自動で使うルールは、全部外れました。Gitの署名や vlt http で使い続けるものは、項目の画面でもう一度許してください。"),
                    ("前のもの", "\(job.hadVault ? "元の保管庫の" : "バックアップの")ファイルを開けるのは、前のパスワードと前の復旧コードだけです。新しい方で足りないものがないと分かるまで、捨てないでください。"),
                ])
            } buttons: { Spacer(); showFile; main("閉じる") { job.stop() } }
        }
    }
}

/// What the owner can take from an export. None is chosen at first, and there is no button for all of them.
private struct ImportList: View {
    @Environment(\.zoom) private var zoom
    let items: [ImportPreview.Named]
    @Binding var chosen: Set<Int>
    @Binding var wanted: String

    private var shown: [Int] {
        guard !wanted.isBlank else { return Array(items.indices) }
        return items.indices.filter { i in
            [items[i].title, items[i].username, items[i].site].contains { $0.localizedStandardContains(wanted) }
        }
    }
    var body: some View {
        let shown = shown
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("名前、ユーザー名、サイトで探す", text: $wanted).textFieldStyle(.roundedBorder).controlSize(.large).styled(.body).exact()
                Text("\(items.count)件のうち\(chosen.count)件").styled(.callout).monospacedDigit().foregroundStyle(Color.soft).fixedSize()
            }.padding(.bottom, 10)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown, id: \.self) { row($0) }
                    if shown.isEmpty { Text("見つかりません").help().padding(14) }
                }
            }
            .frame(height: min(CGFloat(max(shown.count, 1)) * 44 + 2, 224) * zoom)
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.rule) }
        }
    }
    private func row(_ i: Int) -> some View {
        let item = items[i]
        let under = [item.username, item.site].filter { !$0.isBlank }.map(\.visible).joined(separator: "　")
        return Toggle(isOn: Binding { chosen.contains(i) } set: { if $0 { chosen.insert(i) } else { chosen.remove(i) } }) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.title.isBlank ? "名前なし" : item.title.visible).lineLimit(1)
                if !under.isEmpty { Text(verbatim: under).styled(.small).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .toggleStyle(.checkbox).padding(.horizontal, 12).frame(height: 44 * zoom)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

/// How good the password is, before it is used. Four steps, and in words.
private struct StrengthLine: View {
    let strength: Strength?
    let same: Bool
    let text: String

    private var said: (String, Bool) {
        guard let strength, !text.isEmpty else { return ("12文字以上で、推測されにくいもの。つながりのない言葉をいくつか並べると、覚えやすくなります。", true) }
        if same { return ("今までと同じです。違うものにしてください", false) }
        guard strength.isEnough else { return (text.count < 12 ? "短すぎます。12文字以上にしてください" : "推測されやすいです。つながりのない言葉を足してください", false) }
        return (strength.score > 3 ? "とても強いです" : "使えます", true)
    }
    /// What cannot be seen, or would not be typed the same way tomorrow.
    private var remark: String? {
        if text.needsEye { return "日本語か全角などの文字が入っています。ロック画面では、目のボタンを押して文字を出さないと打てません。" }
        if text.contains(where: { !$0.isASCII }) { return "ä や é のような文字が入っています。ほかのキーボードでは打ちにくいことがあります。" }
        return text != text.trimmingCharacters(in: .whitespaces) ? "前か後ろに、空白が入っています" : nil
    }
    var body: some View {
        let (words, good) = said
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(1..<5, id: \.self) { i in
                    Capsule().fill(i <= (text.isEmpty ? 0 : strength?.score ?? 0) ? (good ? Color.mark : .bad) : Color.rule).frame(height: 4)
                }
            }.frame(maxWidth: 240).accessibilityHidden(true)
            if text.isEmpty || strength == nil { Text(words).help() } else {
                Label(words, systemImage: good ? "checkmark" : "xmark.circle").styled(.callout).foregroundStyle(good ? Color.mark : .bad).fixedSize(horizontal: false, vertical: true)
            }
            if let remark { Text(remark).help() }
        }
    }
}

/// A backup, and what opened the vault when it was made.
struct BackupSource: View {
    @Bindable var job: Job
    let submit: () -> Void
    @State private var chooser = Chooser()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let f = job.file { Stored(f.lastPathComponent.visible) } else { Text("ファイルを選んでください").foregroundStyle(Color.soft) }
                Spacer()
                SideButton("選ぶ…") { Task { if let f = await chooser.file(startingIn: job.backupFolder) { job.choose(f) } } }.disabled(chooser.isOpen)
            }
            EntryField("バックアップを作ったときのパスワード", $job.entry, problem: job.problem, submit: submit)
        }
        .disabled(job.busy)
        .onDisappear { chooser.close() }
    }
}

/// One panel of macOS at a time. It does not block the window, so that the automatic lock goes on, and must
/// go away with the page that asked.
@MainActor @Observable final class Chooser {
    private var panel: NSSavePanel?
    var isOpen: Bool { panel != nil }

    func ask(_ new: NSSavePanel) async -> URL? {
        guard panel == nil else { return nil }
        panel = new
        defer { panel = nil }
        return await new.begin() == .OK ? new.url : nil
    }
    func file(_ types: [UTType] = [], startingIn folder: URL? = nil) async -> URL? {
        let new = NSOpenPanel()
        new.directoryURL = folder // macOS ignores one that is not there
        new.allowedContentTypes = types
        return await ask(new)
    }
    func close() { panel?.cancel(nil) }
}
