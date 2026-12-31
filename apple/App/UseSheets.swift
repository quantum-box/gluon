import GluonCore
import SwiftUI

/// A new rule, or a changed one. The agent shows all of it again before it counts.
struct RuleSheet: View {
    let model: AppModel
    let item: Item
    private let start: RuleDraft
    @State private var draft: RuleDraft
    @State private var asking: Asking
    /// What was left already, or shown by an attempt to save. Nobody is told of a slip while still typing.
    @State private var told: Set<RuleDraft.Field> = []
    @State private var refused: [RuleDraft.Field: String] = [:]
    @State private var conflict = false
    @State private var discarding = false
    @State private var more: Bool
    /// The field to bring into view. Counted, so that the same one can be asked for again.
    @State private var place: Place?
    private struct Place: Equatable { let field: RuleDraft.Field, count: Int }
    @FocusState private var focus: RuleDraft.Field?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.zoom) private var zoom

    init(model: AppModel, item: Item, rule: Rule? = nil) {
        let draft = RuleDraft(for: item, among: model.items, changing: rule)
        (self.model, self.item, start) = (model, item, draft)
        _draft = State(initialValue: draft)
        _asking = State(initialValue: model.newAsking())
        _more = State(initialValue: rule != nil)
    }

    private static let advanced: Set<RuleDraft.Field> = [.auth, .header, .port, .body]
    /// These have nothing to type into.
    private static let chosen: Set<RuleDraft.Field> = [.methods, .auth, .body]
    private var changed: Bool { draft != start }
    private var title: String {
        if let before = draft.before { return L("Change the rule “\(before.shortName)”") }
        return draft.forGit ? L("Allow Git Signatures with “\(item.shortName)”") : L("Make a Rule for “\(item.shortName)”")
    }
    private var note: String {
        if conflict { return "" }
        if !draft.isComplete { return L("Please fill in what is empty") }
        return draft.fields.contains { problem($0) != nil } ? L("Please correct what is marked in red") : L("When you press Save, you will be asked to confirm")
    }

    var body: some View {
        ScrollViewReader { reader in
            SheetPage(title: title, note: note) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(sentences(Rule.anybody, draft.forGit ? L("Besides commits, it can be used for tags and signed pushes. It cannot be limited to a repository.") : Rule.unlimited, L("It works for \(Rule.days) days from each time you say yes."))).help()
                    row(.name, L("Name"), draft.forGit ? "" : L("A short name that the AI uses in the command.")) { Plain(L("Name"), $draft.name, prompt: draft.forGit ? "" : L("Example: status")).focused($focus, equals: .name) }
                    if !draft.forGit { server }
                    row(.perHour, L("Limit")) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(L("Up to")).accessibilityHidden(true)
                            Plain(L("Times an hour"), $draft.perHour).focused($focus, equals: .perHour).frame(width: 84 * zoom)
                            Text(L("times an hour")).accessibilityHidden(true)
                        }
                    }
                    if !draft.forGit { details }
                }
                .disabled(asking.waiting)
            } buttons: {
                SideButton(L("Cancel"), key: "esc") { if changed { discarding = true } else { dismiss() } }.keyboardShortcut(.cancelAction).disabled(asking.waiting)
                MainButton(L("Save"), key: "⌘S", action: save).keyboardShortcut("s").disabled(!draft.isComplete || conflict || asking.waiting)
            } told: {
                if conflict { Problem(L("Not saved"), L("This item was changed somewhere else first. Press “Cancel”, look at the item, and then make the rule again.")) }
                if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
            }
            .onChange(of: place) { if let place { reader.scrollTo(place.field, anchor: .center) } }
        }
        .interactiveDismissDisabled()
        .onChange(of: focus) { old, _ in
            if let old { draft.tidy(old) }
            guard let old, !draft.isEmpty(old), told.insert(old).inserted, let p = draft.problem(old) else { return }
            announce(p)
        }
        .onChange(of: draft) { refused = [:] }
        .onChange(of: changed) { model.hasUnsaved = changed }
        .onDisappear { model.hasUnsaved = false }
        .task { await soon { focus = .name } }
        .sheet(isPresented: $discarding) {
            AskPage(title: L("Discard what you typed?"), text: L("It has not been saved yet."), danger: L("Discard"), safe: L("Keep Editing")) { dismiss() }.guarded()
        }
    }

    private func save() {
        guard draft.isComplete, !conflict, !asking.waiting else { return }
        guard let rule = draft.rule else {
            told = Set(RuleDraft.Field.allCases)
            if let first = draft.problems.first { show(first, draft.problem(first)) }
            return
        }
        let was = focus
        focus = nil // given up here: on a busy Mac we would hear too late that the disabled field lost it
        Task {
            await asking(refused: L("Canceled. Nothing was changed")) { [draft] in
                do { try await model.allow(rule, for: item) } catch Failure.revisionConflict {
                    conflict = true
                    return nil
                } catch let f as Failure {
                    guard let at = RuleDraft.field(of: f) else { throw f }
                    refused[at] = f == .alreadyExists ? L("There is already a rule with the same name or for the same purpose") : f.message
                    show(at, refused[at])
                    return nil
                }
                dismiss()
                model.asking.say(draft.before == nil ? L("The rule “\(rule.shortName)” is allowed for \(Rule.days) days. It stops earlier if you press “Stop” or edit the item") : L("The rule “\(rule.shortName)” was changed"))
                return nil
            }
            await soon { if focus == nil, !conflict { focus = was ?? .name } }
        }
    }
    private func show(_ f: RuleDraft.Field, _ why: String?) {
        if Self.advanced.contains(f) { more = true }
        if let why { announce(why) }
        Task {
            await soon {
                if !Self.chosen.contains(f) { focus = f }
                place = .init(field: f, count: (place?.count ?? 0) + 1)
            }
        }
    }

    // MARK: Rows

    /// What is chosen, not typed, is told at once.
    private func problem(_ f: RuleDraft.Field) -> String? { refused[f] ?? (told.contains(f) || f == .auth || f == .methods ? draft.problem(f) : nil) }

    private func row(_ f: RuleDraft.Field, _ label: String, _ help: String = "", @ViewBuilder _ v: () -> some View) -> some View {
        EditRow(label) {
            VStack(alignment: .leading, spacing: 5) {
                v()
                if let p = problem(f) {
                    Label(p, systemImage: "exclamationmark.triangle").styled(.callout).foregroundStyle(Color.bad).fixedSize(horizontal: false, vertical: true)
                } else if !help.isEmpty { Text(help).help() }
            }
        }
        .id(f)
    }

    private var onlyReads: Bool { draft.methods.isSubset(of: [.get, .head]) }

    @ViewBuilder private var server: some View {
        row(.host, L("Server"), L("Always sent with https.")) { Plain(L("Server"), $draft.host, prompt: "api.example.com").focused($focus, equals: .host) }
        row(.path, L("Path"), L("Only the path you write. “/v1/*” means everything below it.")) { Plain(L("Path"), $draft.path, prompt: "/v1/me").focused($focus, equals: .path) }
        row(.methods, L("Allowed actions"), onlyReads ? "" : L("Changing and deleting also work without asking. Choose only what is needed.")) {
            // Rows, not a lazy grid: that one has no first line for the label to stand beside.
            let all = Rule.Http.Method.allCases, wide = zoom >= 1.4 ? 2 : 3
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(stride(from: 0, to: all.count, by: wide)), id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        ForEach(all[i..<min(i + wide, all.count)], id: \.self) { m in
                            Toggle(isOn: Binding { draft.methods.contains(m) } set: { if $0 { draft.methods.insert(m) } else { draft.methods.remove(m) } }) { Text(m.says).fixedSize() }.toggleStyle(.checkbox)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private var detailsInShort: String {
        if onlyReads { return L("\(how), port \(draft.port)") }
        return draft.body == 0 ? L("\(how), port \(draft.port), no content") : L("\(how), port \(draft.port), content up to \(draft.body.asSize)")
    }
    private var details: some View {
        Fold(title: L("More settings"), says: detailsInShort, open: $more) {
            VStack(alignment: .leading, spacing: 14) {
                row(.auth, L("How the secret is sent"), L("Choose what the documentation of the API says.")) {
                    Picker(L("How the secret is sent"), selection: $draft.how) {
                        Text(L("Bearer token (many APIs)")).tag(RuleDraft.How.bearer)
                        Text(L("Basic authentication (with the user name)")).tag(RuleDraft.How.basic)
                        Text(L("In a header with a fixed name")).tag(RuleDraft.How.header)
                    }.labelsHidden().controlSize(menu).fixedSize()
                }
                if draft.how == .header { row(.header, L("Header")) { Plain(L("Header"), $draft.header, prompt: "X-Api-Key").focused($focus, equals: .header) } }
                row(.port, L("Port")) { Plain(L("Port"), $draft.port).focused($focus, equals: .port).frame(width: 84 * zoom) }
                row(.body, L("Limit for the content"), onlyReads ? L("GET and HEAD cannot have content.") : "") {
                    Picker(L("Limit for the content"), selection: $draft.body) { ForEach(sizes, id: \.self) { Text($0 == 0 ? L("No content") : $0.asSize).tag($0) } }.labelsHidden().controlSize(menu).fixedSize()
                }
            }
        }
    }
    /// A menu has only the sizes of the system.
    private var menu: ControlSize { zoom >= 1.4 ? .extraLarge : zoom > 1 ? .large : .regular }
    private var how: String { switch draft.how { case .bearer: L("Bearer token"); case .basic: L("Basic authentication"); case .header: L("Header") } }
    private var sizes: [Int] { Set([0, 16, 64, 256, 1024].map { $0 * 1024 } + [start.body]).sorted() }
}

private extension Rule.Http.Method {
    var says: String {
        switch self {
        case .get: L("GET (read)")
        case .head: L("HEAD (headers)")
        case .post: L("POST (send)")
        case .put: L("PUT (replace)")
        case .patch: L("PATCH (change)")
        case .delete: L("DELETE (delete)")
        }
    }
}

/// Makes a key inside the agent. Asks nothing, like adding any other item.
struct MakeKeySheet: View {
    let model: AppModel
    @State private var title: String
    @State private var asking: Asking
    @State private var making = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, name: String = "") {
        self.model = model
        _title = State(initialValue: name.isBlank ? L("Key for Git signatures") : name)
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: L("Make an SSH Key for Git"), width: 520, note: title.isBlank ? L("Please enter a name") : "") {
            Text(L("This key marks your commits as made by the owner of the key. The key is made inside Gluon, and its private half stays only in the encrypted vault.")).fixedSize(horizontal: false, vertical: true)
            EditRow(L("Name")) { Plain(L("Name"), $title).focused($focused).disabled(making) }
            Text(L("It cannot be used yet after it is made. You allow signatures on the next page. It cannot be used for signing in to servers.")).help()
        } buttons: {
            SideButton(L("Cancel"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(making)
            MainButton(L("Make Key"), key: "↩", busy: making, action: make).keyboardShortcut(.defaultAction).disabled(title.isBlank)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
        .interactiveDismissDisabled(making)
        .task { await soon { focused = true } }
    }
    private func make() {
        guard !making, !title.isBlank else { return }
        making = true
        Task {
            await asking.quietly { [title] in try await model.makeSSHKey(title: title.trimmingCharacters(in: .whitespacesAndNewlines)) }
            making = false
            guard asking.outcome == .none else { return }
            dismiss()
            model.asking.say(L("The key was made. Next, press “Allow Git Signatures…” below"))
        }
    }
}

/// What the owner does alone. Gluon never writes to the settings of git.
struct GitSheet: View {
    let model: AppModel
    let item: Item
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: L("Let Git sign with this key")) {
            Text(L("Gluon does not change your Git settings. Copy the commands and run them in the Terminal yourself. Your usual SSH settings do not change.")).fixedSize(horizontal: false, vertical: true)
            if item.rules.isEmpty { Problem(L("Signatures are not allowed yet"), L("Signatures are refused until you close this page and press “Allow Git Signatures…”."), color: .warn) }
            NumberedStep(1, L("Install a small program that asks Gluon for signatures"), L("Only once on this Mac.")) { CommandBox(L("First command"), Setup.gitProgram, model) }
            if let key = item.publicKey {
                NumberedStep(2, L("Run this in the folder of the repository that you want to sign"), L("Try it with one first. Only that repository changes.")) { CommandBox(L("Second command"), Setup.git(publicKey: key), model) }
                NumberedStep(3, L("Register the public key at GitHub"), L("In the settings of GitHub, under “SSH and GPG keys”, choose “Signing Key” as the type and paste it. This key may be seen by others.")) { CommandBox(L("Public Key"), key, model) }
            }
            Text(L("To stop, run git config --unset commit.gpgsign in that repository.")).help()
        } buttons: { MainButton(L("Close"), key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        .closedByEscape { dismiss() }
    }
}

struct TerminalSheet: View {
    let model: AppModel
    var helpers = Bundle.main.bundleURL.appending(path: "Contents/Helpers").path
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetPage(title: L("Set up vlt")) {
            Text(L("vlt is the command that lets the Terminal and AI ask Gluon for things. It is inside the app, and holds neither the vault nor any key.")).fixedSize(horizontal: false, vertical: true)
            if let path = Setup.path(helpers: helpers) {
                NumberedStep(1, L("Tell the Terminal where vlt is"), L("Gluon does not change your settings. Copy one of these and run it yourself, once. If you have never changed your shell, use the one for zsh.")) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("zsh").styled(.callout)
                        CommandBox(L("Command for zsh"), path.zsh, model)
                        Text("fish").styled(.callout).padding(.top, 4)
                        CommandBox(L("Command for fish"), path.fish, model)
                    }
                }
                NumberedStep(2, L("Open a new Terminal window and try it"), L("If you see how to use it, it works.")) { CommandBox(L("Command to try"), "vlt", model) }
            } else { Problem(L("It cannot be used from where it is now"), L("Move Gluon to the “Applications” folder, and then open it again.")) }
            Facts([
                ("vlt http", L("Sends a request with the secret, within what a rule allows. The AI does not see the secret. Make a rule on the page of the item, and give the AI the command that appears.")),
                ("vlt read", L("Prints a secret as text. You are asked every time, but the program that asked can see it. Let an AI use vlt http whenever possible.")),
                ("vlt run", L("Starts a command with secrets in its environment, in place of the op://… references. You are asked for each one. The command can see the secrets.")),
            ])
        } buttons: { MainButton(L("Close"), key: "↩") { dismiss() }.keyboardShortcut(.defaultAction) }
        .closedByEscape { dismiss() }
    }
}

private extension View {
    func closedByEscape(_ close: @escaping () -> Void) -> some View {
        background { Button("", action: close).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }
}

private struct NumberedStep<Content: View>: View {
    @Environment(\.zoom) private var zoom
    let number: Int; let title: String; let detail: String
    @ViewBuilder var content: Content
    init(_ number: Int, _ title: String, _ detail: String, @ViewBuilder content: () -> Content) { (self.number, self.title, self.detail, self.content) = (number, title, detail, content()) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").monospacedDigit().foregroundStyle(Color.soft).frame(width: 14 * zoom, alignment: .trailing).accessibilityLabel(L("Step \(number)"))
            VStack(alignment: .leading, spacing: 6) {
                Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Text(detail).help()
                content
            }
        }
        .accessibilityElement(children: .contain)
    }
}
