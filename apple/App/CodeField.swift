import GluonCore
import SwiftUI

/// The password or the recovery code of today. Either will do wherever one is asked for.
struct EntryField<Beside: View>: View {
    let prompt: String; @Binding var entry: Entry; var problem: Trouble?
    let submit: () -> Void
    @ViewBuilder var beside: Beside
    init(_ prompt: String, _ entry: Binding<Entry>, problem: Trouble?, submit: @escaping () -> Void, @ViewBuilder beside: () -> Beside = { EmptyView() }) {
        (self.prompt, _entry, self.problem, self.submit, self.beside) = (prompt, entry, problem, submit, beside())
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if entry.usesCode { CodeField(text: $entry.text, first: true, submit: submit) } else { SecretField(prompt: prompt, text: $entry.text, first: true, submit: submit) }
                beside
            }
            if let problem { Problem(problem) }
            TextButton(entry.usesCode ? L("Use Password") : L("Use Recovery Code")) { entry.usesCode.toggle() }
        }
    }
}
/// All 74 characters stay in view, or nobody can compare them. Shown at first for the same reason; the eye hides
/// them. Whoever has the file does not have to type any of them.
struct CodeField: View {
    @Binding var text: String; var first = false; let submit: () -> Void
    @State private var hidden = false
    @State private var chooser = Chooser()
    @State private var unread = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Group {
                    if hidden { SecureField(L("Recovery code"), text: $text) } else {
                        TextField(L("Recovery code (VLT1-…)"), text: $text, axis: .vertical).lineLimit(2...5)
                            // What is pasted may end with a line break. It means "go" too.
                            .onChange(of: text) { if text.contains(where: \.isNewline) { text.removeAll(where: \.isNewline); submit() } }
                    }
                }
                .textFieldStyle(.roundedBorder).controlSize(.large).styled(.body, mono: true).exact().focused($focused).onSubmit { if !isRepeat { submit() } }.accessibilityLabel(L("Recovery code"))
                IconButton(hidden ? "eye" : "eye.slash", hidden ? L("Show what is typed") : L("Hide what is typed")) {
                    hidden.toggle()
                    Task {
                        await soon { focused = true }
                        await soon { caretToEnd() }
                    }
                }.padding(.top, 2)
            }
            TextButton(L("Read from a File…"), action: read).disabled(chooser.isOpen)
            if unread { Problem(L("No recovery code was found"), L("Choose the PDF that you saved with Gluon, or type the code above.")) }
        }
        .task { if first { await soon { focused = true } } }
        .onChange(of: enabled) { if enabled, first { focused = true } }
        .onDisappear { chooser.close() }
    }
    private func read() {
        Task {
            guard let file = await chooser.file([.pdf]) else { return }
            let code = await RecoveryPage.code(from: file)
            unread = code == nil
            if let code { text = code }
        }
    }
}
