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
    /// The first run ends with adding an item, which needs the open vault's own screen.
    var addFirst: () -> Void = {}
    @State private var stopping = false
    @State private var chooser = Chooser()
    @State private var typedShown = false

    var body: some View {
        page.id(job.page).transition(.opacity)
            .animation(still ? nil : .easeInOut(duration: 0.2), value: job.page)
            .navigationTitle(job.kind == .firstRun ? "Gluonの準備" : "Gluon")
            .sheet(isPresented: $stopping) {
                AskPage(title: "ここでやめますか？", text: "今書いている紙は使えなくなります。捨ててください。" + whatStays, danger: "やめる", safe: "続ける") { job.stop() }.guarded()
            }
    }

    @ViewBuilder private var page: some View {
        switch job.page {
        case .about: about
        case .allow: allow
        case .file: if job.kind == .importing { export } else { backup }
        case .credential: credential
        case .found: if job.kind == .importing { preview } else if job.kind == .rescue { readable } else { checked }
        case .code: code
        case .typeCode: typeCode
        case .words: words
        case .typeWords: typeWords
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
        case .firstRun: ["はじめに", "常駐を許可する", "紙に書く", "紙を見て入力する", "最初の項目"]
        case .recovery: ["パスワードを入れる", "紙に書く", "紙を見て入力する"]
        case .rotation: ["知っておくこと", "今のパスワード", "新しい復旧コード", "新しいパスワード", "入れ替える"]
        case .importing: ["ファイルを選ぶ", "中身を確かめる", "ファイルを消す"]
        case .rescue: ["中身を調べる", "結果を確かめる", "紙に書く", "紙を見て入力する", "移す"]
        case .restore: ["ファイルを確かめる", "紙に書く", "紙を見て入力する", "復元する"]
        case .startOver: ["知っておくこと", "紙に書く", "紙を見て入力する"]
        case .backup, .verify: []
        }
    }
    private var now: Int {
        switch (job.kind, job.page) {
        case (.firstRun, .done), (.importing, .done): steps.count - 1 // something is still to be done there
        case (_, .done): steps.count
        case (_, .last): steps.count - 1
        case (_, .about): 0
        case (.rotation, .credential): 1
        case (.rotation, .code), (.rotation, .typeCode): 2
        case (.rotation, _): 3
        case (.firstRun, .allow): 1
        case (.firstRun, .words), (.rescue, .words): 2
        case (.firstRun, .typeWords), (.rescue, .typeWords): 3
        case (.recovery, .code), (.restore, .words), (.startOver, .words): 1
        case (.recovery, .typeCode), (.restore, .typeWords), (.startOver, .typeWords): 2
        case (.rescue, .found), (.importing, .found): 1
        default: 0
        }
    }

    private func step(
        _ title: String, _ detail: String = "", stop: String?, @ViewBuilder _ content: () -> some View, @ViewBuilder buttons: () -> some View
    ) -> some View {
        StepWindow(job: name, steps: steps, now: now, title: title, detail: detail, stop: stop, asking: job.asking, content: content, buttons: buttons)
    }
    private func go() { Task { await job.next() } }
    private func quit() { if job.onPaper { stopping = true } else { job.stop() } }

    /// `types` is for a page with a field: Return belongs to that one, because a key equivalent could run
    /// before the input method. `final` steps have no Return at all.
    private func main(_ title: String, _ symbol: String? = nil, types: Bool = false, final: Bool = false, _ act: (() -> Void)? = nil) -> some View {
        MainButton(title, symbol, key: final ? nil : "↩", busy: job.busy, action: act ?? go)
            // One that is off and has a key would turn grey.
            .keyboardShortcut(types || final || !job.ready ? nil : .defaultAction)
            .disabled(!job.ready)
    }
    private var quitButton: some View { SideButton("やめる", key: "esc", action: quit).keyboardShortcut(.cancelAction).disabled(job.working) }
    private func back(_ title: String = "戻る") -> some View { SideButton(title) { Task { await job.back() } }.disabled(job.working) }
    /// Beside the one way back, wherever there is something to give up.
    @ViewBuilder private var quitBeside: some View {
        if job.kind != .firstRun { TextButton("やめる", action: quit).keyboardShortcut(.cancelAction).disabled(job.working) }
    }
    @ViewBuilder private var problem: some View { if let p = job.problem { Problem(p) } }

    /// What is as good as before if the owner stops on the way.
    private var whatStays: String {
        switch job.kind {
        case .recovery: "前の復旧コードがあれば、そのまま使えます。"
        case .rotation: "今までのパスワードと紙は、そのまま使えます。"
        case .firstRun: "保管庫はまだできていません。"
        default: job.hadVault ? "今までの保管庫は、そのまま残ります。" : "まだ何も変わっていません。"
        }
    }
    private var stopOnPaper: String {
        switch job.kind {
        case .firstRun: job.page == .words ? "保管庫はまだできていません。書きかけの紙は捨ててください。" : "保管庫はまだできていません。この紙は使えないので、捨ててください。"
        case .recovery: "前の復旧コードがあれば、そのまま使えます。今書いた紙は使えないので、捨ててください。"
        case .rotation: "まだ何も変わっていません。今までのパスワードと紙が使えます。今書いた紙は捨ててください。"
        default: "\(whatStays)今書いた紙は使えないので、捨ててください。"
        }
    }
    /// Two sets of papers are on the table.
    @ViewBuilder private var markAsNew: some View {
        if job.kind == .rotation { Label("紙に「新」と書いて、今までの紙と分けてください。", systemImage: "pencil").styled(.callout) }
    }

    // MARK: Before

    @ViewBuilder private var about: some View {
        switch job.kind {
        case .rotation:
            step("パスワードと鍵を入れ替える", "パスワードか復旧コードを、誰かに見られたかもしれないときに使います。", stop: "最後の「入れ替える」を押すまで、何も変わりません。") {
                VStack(alignment: .leading, spacing: 18) {
                    if let b = job.blocked { Problem(b) }
                    if job.repeats { Problem("前の入れ替えは、途中で止まっています", "はじめからやり直します。途中で書いた新しい紙は捨ててください。", color: .warn) }
                    Facts([
                        ("新しくなる", "マスターパスワード、復旧コード、中身を守る鍵"), ("変わらない", "保存した項目。サイトごとのパスワードもそのままです。"),
                        ("残る危険", "自分で作ったバックアップは、昔のパスワードで開けるままです。終わったら新しく作り、新しいパスワードで開けることを確かめてから、前のものを消してください。自動バックアップは、新しいものを確かめた後に、前のものが消えます。外してあるディスクのものは、つなぐまで残ります。"), ("用意するもの", "紙とペン。続けて使える10分。"),
                    ])
                }
            } buttons: { quitButton; Spacer(); main("始める") }
        case .startOver:
            step("空の保管庫で新しく始める", stop: "何も変わりません。") {
                VStack(alignment: .leading, spacing: 18) {
                    Facts([
                        ("失うもの", "今までの項目は、1つも入りません。"), ("残るもの", "今までの保管庫のファイル。消しませんが、アプリからは開けなくなります。"),
                        ("前の紙", "見つかったら、捨てずに取っておいてください。残したファイルを開けるのは、その紙だけです。"),
                    ])
                    Toggle("今までの項目が入らないことを確認しました", isOn: $job.understood).toggleStyle(.checkbox)
                }
            } buttons: { quitButton; Spacer(); main("新しいパスワードを決める", final: true) }
        default:
            step("パスワードを1か所にまとめる", "覚えるのは、マスターパスワード1つだけになります。", stop: "まだ何も作っていません。") {
                Facts([
                    ("置く場所", "このMacの中だけ。暗号化して保存します。"), ("開けられる人", "マスターパスワードか、復旧コードを持つ人だけ。両方なくすと、作った人にも開けられません。"),
                    ("用意するもの", "紙とペン。10分ほど。"),
                ])
            } buttons: {
                TextButton("バックアップから復元…") { Task { await job.restoreInstead() } }
                Spacer()
                main("始める") { Task { await job.startInstead() } }
            }
        }
    }

    @ViewBuilder private var allow: some View {
        let misplaced = setup.step == .misplaced
        step("Gluonの常駐を許可する", "画面を閉じた後も保管庫を預かり、Touch IDとブラウザでの入力を受け持つ部分です。Macの設定で一度だけ許可します。", stop: "まだ何も作っていません。") {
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
            back()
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
            step("今のパスワードを入れる", "忘れたときは、今の復旧コードでも進めます。", stop: "何も変わりません。") { field } buttons: { back(); quitBeside; Spacer(); main("次へ", types: true) }
        } else {
            step("復旧コードを作る", "マスターパスワードを忘れても、このコードだけで保管庫を開けます。パスワードと同じくらい大事な紙になります。", stop: "何も変わりません。") { field } buttons: { quitButton; Spacer(); main("次へ", types: true) }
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
                FieldRow("復旧コード", last: true) { Text("前の紙は、新しい保管庫では使えません。移した後に作り直します。").fixedSize(horizontal: false, vertical: true) }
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
        return step(p?.items == 0 ? "取り込める項目がありません" : "\(p?.items ?? 0)件を取り込めます", "1Passwordの中身は変わりません。", stop: "何も取り込みません。書き出したファイルは残っているので、消してください。") {
            VStack(spacing: 0) {
                Hairline()
                FieldRow("取り込む") {
                    VStack(alignment: .leading, spacing: 3) {
                        number(p?.items ?? 0)
                        Text((p.map { $0.archived > 0 ? "うち\($0.archived)件は、1Passwordでアーカイブ済みの項目です。" : "" } ?? "") + "前にも取り込んだなら、同じ項目が2つになります").help()
                    }
                }
                if !kept.isEmpty {
                    FieldRow("形を変える") {
                        VStack(alignment: .leading, spacing: 5) { counts(kept); Text("使えない形なので、文字のまま「ほかの欄」に残します").help() }
                    }
                }
                FieldRow("取り込めない", last: true) { if lost.isEmpty { Text("ありません") } else { VStack(alignment: .leading, spacing: 5) { counts(lost) } } }
                problem.padding(.top, 12)
            }
        } buttons: { quitButton; Spacer(); main("\(p?.items ?? 0)件を取り込む") }
    }
    private func counts(_ all: [ImportPreview.Left]) -> some View {
        ForEach(Array(all.enumerated()), id: \.offset) { _, l in
            HStack { Text(l.name); Spacer(); Text("\(l.count)件").monospacedDigit() }.accessibilityElement(children: .combine)
        }
    }

    // MARK: Paper

    private var code: some View {
        step("このコードを紙に書く", "左から右へ、番号の順に書きます。写真やメモアプリには残さないでください。", stop: stopOnPaper) {
            VStack(alignment: .leading, spacing: 14) {
                PaperGrid(parts: Job.groups(of: job.code), columns: 4, style: .number, lead: ("VLT1", "ここも書いてください"))
                markAsNew
            }
        } buttons: { quitButton; Spacer(); main("紙に書いた") }
    }

    private var typeCode: some View {
        step("紙を見て、入力する", "大文字と小文字、間の「-」は気にしなくて大丈夫です。", stop: stopOnPaper) {
            VStack(alignment: .leading, spacing: 14) {
                CodeField(text: $job.typed, first: true, submit: go).disabled(job.busy)
                problem
                markAsNew
            }
        } buttons: { back("もう一度見る"); quitBeside; Spacer(); main(job.kind == .recovery ? "登録する" : "次へ", types: true) }
    }

    private var words: some View {
        step(
            job.own == nil ? "この6語を紙に書く" : "自分で決めて、紙に書く",
            job.own != nil ? "12文字以上で、推測されにくいものにしてください。" : (job.kind == .firstRun ? "ほかの全部を開く、マスターパスワードです。" : "これから使う、新しいマスターパスワードです。") + "写真やメモアプリには残さないでください。",
            stop: stopOnPaper
        ) {
            // Closer together where a line more is told, so that the ways out below stay in the smallest window.
            VStack(alignment: .leading, spacing: job.kind == .firstRun ? 14 : 8) {
                if job.own != nil { own; markAsNew } else if !job.words.isEmpty {
                    PaperGrid(parts: job.words, columns: 3)
                    markAsNew
                    VStack(alignment: .leading, spacing: 4) {
                        Text("入力するときは「-」でつなぎます").styled(.callout)
                        Text(verbatim: job.words.joined(separator: "-")).styled(.body, mono: true).fixedSize(horizontal: false, vertical: true)
                    }
                }
                problem
                if job.own == nil {
                    HStack(spacing: 18) {
                        TextButton("別の案にする") { Task { await job.suggest() } }
                        TextButton("自分で決める…") { job.own = "" }
                    }.disabled(job.busy)
                }
            }
        } buttons: {
            if job.kind == .firstRun { back() } else { quitButton }
            Spacer()
            main("紙に書いた", types: job.own != nil)
        }
    }
    @ViewBuilder private var own: some View {
        VStack(alignment: .leading, spacing: 10) {
            OwnPassword(text: Binding { job.own ?? "" } set: { if job.own != nil { job.own = $0 } }, submit: go)
            if job.own?.isEmpty == false {
                if job.isSameAsNow { judged("今までと同じです。違うものにしてください", good: false) } else {
                    judged(job.strong ? "使えます" : "弱すぎます。つながりのない言葉を足して、12文字以上にしてください", good: job.strong)
                }
            }
            TextButton("6語の案を使う") {
                job.own = nil
                if job.words.isEmpty { Task { await job.suggest() } }
            }
        }
    }
    private func judged(_ text: String, good: Bool) -> some View {
        Label(text, systemImage: good ? "checkmark" : "xmark.circle").styled(.callout).foregroundStyle(good ? Color.mark : .bad).fixedSize(horizontal: false, vertical: true)
    }

    private var typeWords: some View {
        // The last step before an empty vault takes the place of the old one has no Return.
        let final = job.kind == .startOver
        return step("紙を見て、入力する", "書き間違いがないかを、今のうちに確かめます。" + (job.own == nil ? "語の間は「-」でつなぎます。小文字で入力してください。" : ""), stop: stopOnPaper) {
            VStack(alignment: .leading, spacing: 14) {
                SecretField(prompt: "紙に書いたパスワード", text: $job.typed, mono: true, shown: $typedShown, first: true) { if !final { go() } }.disabled(job.busy)
                problem
                markAsNew
            }
        } buttons: {
            back("もう一度見る")
            quitBeside
            Spacer()
            main(job.kind == .firstRun ? "保管庫を作る" : final ? "空の保管庫を作る" : "次へ", types: true, final: final)
        }
        // Nobody finds a slip in dots.
        .onChange(of: job.problem) { if job.problem != nil { typedShown = true } }
    }

    // MARK: The end

    @ViewBuilder private var last: some View {
        switch job.kind {
        case .rotation:
            step(
                "入れ替えます", "少し時間がかかります。終わるとロックするので、新しいパスワードで開いてください。",
                stop: job.committing ? nil : "まだ何も変わっていません。今までのパスワードと紙が使えます。"
            ) {
                VStack(alignment: .leading, spacing: 18) {
                    Facts([
                        ("使えなくなる", "今までのマスターパスワードと復旧コード"), ("Touch ID", "次に新しいパスワードで開くまで、使えません"),
                        ("古い紙", "新しいパスワードで開いて、新しいバックアップを作り、それが新しいパスワードで開けると確かめるまで、捨てないでください"),
                    ])
                    if job.committing {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("入れ替えています。Macを閉じないでください").fontWeight(.medium) }
                            .onAppear { announce("入れ替えています。Macを閉じないでください") }
                    }
                    problem
                }
            } buttons: { back(); quitBeside; Spacer(); main("入れ替える", final: true) }
        default:
            let n = job.kind == .rescue ? job.found?.items ?? 0 : job.report?.items ?? 0
            step(
                "\(n)件を\(job.kind == .rescue ? "移し" : "復元し")ます", job.hadVault ? "元の保管庫のファイルは消しません。" : "新しい保管庫に入れます。",
                stop: job.committing ? nil : stopOnPaper
            ) { problem } buttons: { back(); quitBeside; Spacer(); main(job.kind == .rescue ? "移す" : "復元する", final: true) }
        }
    }

    @ViewBuilder private var done: some View {
        switch job.kind {
        case .firstRun:
            step("保管庫ができました", "最初の項目を入れて、使い方を試します。", stop: "保管庫はもうできています。いつでも続けられます。") {
                VStack(spacing: 0) {
                    Hairline()
                    Way("1Passwordから取り込む…", "書き出したファイルを使います") { model.begin(.importing) }
                    Way("復旧コードを作る…", "パスワードを忘れたときに開ける、もう1つの方法です。紙が要ります") { model.begin(.recovery) }
                }
            } buttons: {
                TextButton("あとで") { job.stop() }
                Spacer()
                main("最初の項目を追加", "plus") { job.stop(); addFirst() }
            }
        case .recovery:
            step("登録しました", stop: nil) {
                Facts([
                    ("これから", "この紙で保管庫を開けます。マスターパスワードの紙とは、別の場所に置いてください。"), ("前の紙", "前の紙があれば、今の保管庫には使えなくなりました。前に作ったバックアップは、自動のものも、前の紙で開けます。捨ててください。"),
                    ("残る危険", "前の紙を見られたかもしれないなら、これだけでは足りません。鍵を入れ替えてください。前に作ったバックアップは、新しいものを確かめてから消します。"),
                ])
            } buttons: { Spacer(); main("閉じる") { job.stop() } }
        case .importing:
            step("\(job.preview?.items ?? 0)件を取り込みました", "最後に、書き出したファイルを消します。", stop: "暗号化されていないファイルが残ったままです。") {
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
            step("\(n)件を\(job.kind == .rescue ? "移し" : "復元し")ました", "これからは、新しい紙のパスワードで開きます。", stop: nil) {
                Facts([
                    ("復旧コード", "新しい保管庫には、まだありません。続けて作れます。"),
                    ("ルール", "自動で使うルールは、全部外れました。Gitの署名や vlt http で使い続けるものは、項目の画面でもう一度許してください。"),
                    ("前の紙", "まだ捨てないでください。\(job.hadVault ? "元の保管庫の" : "バックアップの")ファイルを開けるのは、前の紙だけです。新しい方で足りないものがないと分かったら、捨てます。"),
                ])
            } buttons: {
                TextButton("あとで") { job.stop() }
                Spacer()
                main("新しい復旧コードを作る") { model.begin(.recovery) }
            }
        }
    }
}

/// Shown while it is made up, because it is copied from here onto paper.
private struct OwnPassword: View {
    @Binding var text: String
    let submit: () -> Void
    @State private var shown = true
    var body: some View { SecretField(prompt: "マスターパスワード", text: $text, mono: true, shown: $shown, first: true, submit: submit) }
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
