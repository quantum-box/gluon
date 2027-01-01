import GluonCore
import SwiftUI

/// One value in letters that can be read from afar, to type it into a television or another computer.
struct LargeSheet: View {
    @Environment(\.zoom) private var zoom
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    let part: SecretPart

    var body: some View {
        SheetPage(title: model.selected.map { L("\($0.name(of: part)) of “\($0.shortName)”") } ?? "", width: 640) {
            // Nothing is left here once the page behind it hides the value.
            if let text = model.revealed[part] { Large(text: text) }
        } buttons: {
            MainButton(L("Close"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .onChange(of: model.revealed[part] == nil, initial: true) { _, gone in if gone { dismiss() } }
    }
}

/// Every letter with its number, as sites ask for "the 3rd and the 7th letter".
struct Large: View {
    @Environment(\.zoom) private var zoom
    let text: String

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44 * zoom), spacing: 4)], alignment: .leading, spacing: 10) {
            ForEach(Array(text.enumerated()), id: \.offset) { i, c in
                VStack(spacing: 2) {
                    Text(verbatim: c == " " || c == "\n" ? "␣" : String(c)).font(.system(size: 32 * zoom, weight: .medium, design: .monospaced)).foregroundStyle(color(c))
                    Text(verbatim: String(i + 1)).styled(.small).monospacedDigit().foregroundStyle(Color.soft)
                }
                .frame(width: 44 * zoom).padding(.vertical, 6).background(.primary.opacity(i.isMultiple(of: 2) ? 0.05 : 0), in: .rect(cornerRadius: 6))
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(text.map(String.init).joined(separator: " "))
        HStack(spacing: 16) {
            Text(L("Letter"))
            Text(L("Digit")).foregroundStyle(Color.mark)
            Text(L("Symbol")).foregroundStyle(Color.warn)
        }
        .styled(.callout).accessibilityHidden(true)
    }
    private func color(_ c: Character) -> Color { c.isNumber ? .mark : c.isLetter ? .primary : .warn }
}

/// The passwords that were made lately, for one that was used somewhere and never saved.
struct MadeSheet: View {
    let model: AppModel
    @State private var all: [Made]?
    @State private var shown: (id: Data, text: String)?
    @State private var asking: Asking
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel) {
        self.model = model
        _asking = State(initialValue: model.newAsking())
    }

    var body: some View {
        SheetPage(title: L("Passwords That Were Made"), note: L("The latest 50 stay here, for 30 days")) {
            if let all {
                if all.isEmpty { Text(L("None yet. A password that you let Gluon make appears here, even if you never save it.")).foregroundStyle(Color.soft).fixedSize(horizontal: false, vertical: true) }
                VStack(spacing: 0) {
                    ForEach(all) { m in
                        let text = shown.flatMap { $0.id == m.id ? $0.text : nil }
                        FieldRow(m.date.formatted(date: .abbreviated, time: .shortened), last: m.id == all.last?.id) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: m.site.isBlank ? L("No site") : m.site.visible).fixedSize(horizontal: false, vertical: true)
                                if let text { Stored(text, mono: true) } else { Hidden(name: L("Password")) }
                            }
                        } action: {
                            IconButton(text == nil ? "eye" : "eye.slash", text == nil ? L("Show \(L("Password"))") : L("Hide \(L("Password"))")) { if text == nil { show(m) } else { shown = nil } }
                            IconButton("doc.on.doc", L("Copy \(L("Password"))")) { copy(m) }
                        }
                    }
                }
                .disabled(asking.waiting)
            }
        } buttons: {
            MainButton(L("Close"), key: "esc") { dismiss() }.keyboardShortcut(.cancelAction).disabled(asking.waiting)
        } told: {
            if asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
        }
        .task { await asking.quietly { all = try await model.made() } }
    }

    private func show(_ m: Made) {
        Task { await asking(refused: L("Canceled. Nothing was shown")) {
            shown = (m.id, try await model.reveal(m))
            return nil
        } }
    }
    private func copy(_ m: Made) {
        Task { await asking(refused: L("Canceled. Nothing was copied")) {
            try await model.copy(m)
            return L("Copied: \(L("Password")). It is removed from the clipboard after 60 seconds")
        } }
    }
}
