import AppKit
import GluonCore
import SwiftUI

/// Only for what is no secret. The agent copies secrets, and takes them away again.
@MainActor enum Clip {
    static var put: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }
}

/// Something to paste into a terminal. Always shown whole, because whoever runs it must be able to read it.
struct CommandBox: View {
    let model: AppModel
    let name: String
    let text: String
    /// The page under it tells what was copied.
    let told: Bool
    @State private var copied = 0

    init(_ name: String, _ text: String, _ model: AppModel, told: Bool = false) { (self.name, self.text, self.model, self.told) = (name, text, model, told) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: text).styled(.callout, mono: true).textSelection(.enabled).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel(L("\(name), \(text)"))
            IconButton(copied > 0 ? "checkmark" : "doc.on.doc", L("Copy \(name)")) {
                Clip.put(text)
                model.plainCopied(told ? name : nil)
                copied += 1
                if !told { announce(L("Copied: \(name)")) }
            }
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 8).background(.primary.opacity(0.06), in: .rect(cornerRadius: 6))
        .task(id: copied) {
            guard copied > 0 else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = 0 }
        }
    }
}

/// Folded away until it is wanted. A button, so that the keyboard and VoiceOver reach it like any other.
struct Fold<Content: View>: View {
    @Environment(\.zoom) private var zoom
    let title: String
    var says = ""
    @Binding var open: Bool
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { open.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").styled(.small, .semibold).foregroundStyle(Color.soft).frame(width: 12 * zoom)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).fontWeight(.medium)
                        if !open, !says.isEmpty { Text(says).help() }
                    }
                    Spacer(minLength: 0)
                }.contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(open ? L("Open") : L("Closed. \(says)"))
            if open { content }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// On the page of an item: what may be used without a question, and how `vlt` names its fields.
struct UseSection: View {
    let model: AppModel
    let desk: Desk
    let item: Item
    @State private var open: Bool

    init(model: AppModel, desk: Desk, item: Item) {
        (self.model, self.desk, self.item) = (model, desk, item)
        _open = State(initialValue: !item.rules.isEmpty || item.publicKey != nil || item.kind == .token)
    }

    private var references: [Reference] { item.references(among: model.items) }

    var body: some View {
        Fold(title: item.kind == .sshKey ? L("Use with Git, in the Terminal and with AI") : L("Use in the Terminal and with AI"), open: $open) {
            VStack(alignment: .leading, spacing: 22) {
                if ![.note, .card, .address].contains(item.kind) { rules }
                names
            }
        }
        .padding(.top, 22)
        // Also one that another window added.
        .onChange(of: item.rules.isEmpty) { if !item.rules.isEmpty { open = true } }
    }

    // MARK: Rules

    private var rules: some View {
        VStack(alignment: .leading, spacing: 12) {
            title(L("Automatic rules"))
            if item.rules.isEmpty { Text(noRule).help() } else {
                Text(sentences(Rule.anybody, item.rules.contains { $0.http != nil } ? Rule.unlimited : "")).help()
                VStack(spacing: 0) {
                    ForEach(item.rules) { r in
                        Hairline()
                        row(r).padding(.vertical, 12)
                    }
                    Hairline()
                }
            }
            if desk.mayAddRule(to: item) || item.publicKey != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { ruleButtons }.fixedSize()
                    VStack(alignment: .leading, spacing: 8) { ruleButtons }
                }
            } else if item.rules.count >= Rule.most { Text(L("An item can have at most \(Rule.most) rules.")).help() }
        }
    }
    @ViewBuilder private var ruleButtons: some View {
        if desk.mayAddRule(to: item) { SideButton(item.kind == .sshKey ? L("Allow Git Signatures…") : L("Make a Rule…"), "plus") { desk.addRule() }.disabled(!desk.canSave) }
        if item.publicKey != nil { SideButton(L("How to Set Up Git…")) { desk.explainGit() }.disabled(desk.busy) }
    }
    private var noRule: String {
        let secret = item.kind.secretName.lowercased() // within a sentence
        if item.kind == .sshKey {
            return item.publicKey == nil ? L("This key cannot sign for Git. Only Ed25519 keys work.") : L("None yet. Until you allow it, this key cannot be used for signatures. Once allowed, it signs for Git without asking, up to the limit you set.")
        }
        return item.hasSecret ? L("None yet. With a rule, the \(secret) can be sent without asking, but only to the server you choose. The AI that you ask does not see the \(secret).") : L("A rule cannot be made, because there is no \(secret).")
    }

    private func row(_ r: Rule) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(verbatim: r.shortName).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if r.until == nil || r.isEnding() {
                    TextButton(L("Renew…")) { if !isRepeat { desk.renew(r) } }.accessibilityLabel(L("Renew the rule “\(r.shortName)”")).help(L("Allows the same for \(Rule.days) days from now")).fixedSize()
                }
                TextButton(L("Change…")) { desk.change(r) }.accessibilityLabel(L("Change the rule “\(r.shortName)”")).fixedSize()
                TextButton(L("Stop")) { if !isRepeat { desk.stop(r) } }.accessibilityLabel(L("Stop the rule “\(r.shortName)”")).help(L("Stops it at once, without asking")).fixedSize()
            }
            .disabled(!desk.canSave || model.settling)
            Facts(r.facts).styled(.callout)
            if let command = r.command {
                CommandBox(L("Command to give to an AI"), command, model, told: true)
                if r.commandNeedsMore { Text(L("Replace “REST” with whatever fits the request.")).help() }
                if r.commandMayHaveBody { Text(L("To send content, add --stdin and -H 'Content-Type: application/json' at the end, and pass the content through standard input.")).help() }
            } else if r.http != nil { Text(L("The name contains characters that cannot be seen, so no command can be shown. Please type the name again with “Change…”.")).help() }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Names

    private var names: some View {
        VStack(alignment: .leading, spacing: 12) {
            title(L("How to refer to a field"))
            if let why = item.whyNoReference(among: model.items) { Text(why).help() } else if references.isEmpty { Text(L("There is no field that can be referred to.")).help() } else {
                Text(L("Text to write in a settings file or a command in place of the secret itself. Gluon asks you every time it is read with vlt read. The program that asked can see what it reads.")).help()
                VStack(spacing: 0) {
                    ForEach(references) { r in
                        FieldRow(r.label, last: r == references.last) { Text(verbatim: r.text).styled(.callout, mono: true).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } action: {
                            IconButton("doc.on.doc", L("Copy Reference to \(r.label)")) { desk.put(r.text, as: L("Reference to \(r.label)")) }
                            IconButton("terminal", L("Copy Command That Reads \(r.label)")) { desk.put(r.command, as: L("Command that reads \(r.label)")) }
                        }
                    }
                }
            }
            TextButton(L("Set Up vlt…")) { desk.explainTerminal() }.disabled(desk.busy)
        }
    }
    private func title(_ text: String) -> some View { Text(text).fontWeight(.semibold).accessibilityAddTraits(.isHeader) }
}
