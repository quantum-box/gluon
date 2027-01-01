import GluonCore
import SwiftUI

struct Large: Identifiable {
    let id = UUID()
    let name: String
    let text: String
}

/// One value in letters that can be read from afar, each with its number.
struct LargePage: View {
    let large: Large
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @ScaledMetric private var size = 32.0

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: size * 1.4), spacing: 4)], alignment: .leading, spacing: 10) {
                    ForEach(Array(large.text.enumerated()), id: \.offset) { i, c in
                        VStack(spacing: 2) {
                            Text(verbatim: c.isWhitespace ? "␣" : String(c)).font(.system(size: size, weight: .medium, design: .monospaced)).foregroundStyle(c.isNumber ? Color.mark : c.isLetter ? .primary : .orange)
                            Text(verbatim: String(i + 1)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 6).background(.primary.opacity(i.isMultiple(of: 2) ? 0.05 : 0), in: .rect(cornerRadius: 6))
                    }
                }
                .padding(20).accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: large.text.map(String.init).joined(separator: " ")))
            }
            .navigationTitle(Text(verbatim: large.name)).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
        // A sheet lies above what covers the rest of the app.
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
    }
}

/// The passwords that were made lately, for one that was used somewhere and never saved.
struct MadePage: View {
    let model: VaultModel
    @State private var all: [Made]?
    @State private var shown: (id: Data, text: String)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            List {
                if let all, !all.isEmpty {
                    Section { ForEach(all) { row($0) } } footer: { Text("The latest 50 stay here, for 30 days.") }
                }
            }
            .overlay { if all?.isEmpty == true { ContentUnavailableView("None yet", systemImage: "wand.and.sparkles", description: Text("A password that you let Gluon make appears here, even if you never save it.")) } }
            .navigationTitle("Passwords that were made").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
        .task { all = await model.made() }
    }
    private func row(_ m: Made) -> some View {
        let text = shown.flatMap { $0.id == m.id ? $0.text : nil }
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: m.date.formatted(date: .abbreviated, time: .shortened) + (m.site.isBlank ? "" : " · " + m.site.visible)).font(.subheadline).foregroundStyle(.secondary)
                if let text { Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled) } else { Text(verbatim: "••••••••••").accessibilityLabel("Hidden") }
            }
            Spacer(minLength: 8)
            Group {
                Button(text == nil ? "Show" : "Hide", systemImage: text == nil ? "eye" : "eye.slash") {
                    if text != nil { shown = nil } else { Task { if let value = await model.reveal(m) { shown = (m.id, value) } } }
                }
                Button("Copy", systemImage: "doc.on.doc") { Task { if let value = await model.reveal(m) { model.put(value) } } }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
        }
    }
}
