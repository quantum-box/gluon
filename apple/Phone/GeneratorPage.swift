import GluonCore
import SwiftUI

/// Makes a password for anything, also where there is no item yet. Needs no open vault.
struct GeneratorPage: View {
    enum Form: Hashable { case characters, words, digits }

    let model: VaultModel
    /// Goes to the items, where a new one is filled in.
    let save: (String) -> Void
    @State private var form = Form.characters
    @State private var length = 20.0
    @State private var digits = 6.0
    @State private var symbols = true
    @State private var text = ""

    var body: some View {
        NavigationStack {
            SwiftUI.Form {
                Section {
                    colored.font(.title2.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, minHeight: 88, alignment: .center).multilineTextAlignment(.center)
                        .accessibilityLabel(Text(verbatim: text.map(String.init).joined(separator: " ")))
                    Button("Copy", systemImage: "doc.on.doc", action: copy)
                    Button("Make another one", systemImage: "arrow.clockwise", action: make)
                    if model.canEdit { Button("Save as a new login", systemImage: "plus") { save(text) } }
                }
                .disabled(text.isEmpty)
                Section {
                    Picker("Kind of password", selection: $form) {
                        Text("Characters").tag(Form.characters)
                        Text("Words").tag(Form.words)
                        Text("Digits").tag(Form.digits)
                    }
                    .pickerStyle(.segmented)
                    switch form {
                    case .characters:
                        slider($length, 12...40)
                        Toggle("Use symbols", isOn: $symbols)
                    case .words: EmptyView()
                    case .digits: slider($digits, 4...12)
                    }
                } footer: {
                    switch form {
                    case .characters: Text("For sites. Gluon remembers it for you.")
                    case .words: Text("Easy to type and to remember, such as for a computer or Wi-Fi.")
                    case .digits: Text("Only for what takes nothing else, such as a PIN. A short one is easy to guess.")
                    }
                }
            }
            .navigationTitle("Generator")
        }
        .onAppear { if text.isEmpty { make() } }
        .onChange(of: form) { make() }
        .onChange(of: Int(length)) { make() }
        .onChange(of: Int(digits)) { make() }
        .onChange(of: symbols) { make() }
    }

    private func slider(_ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Slider(value: value, in: range, step: 1) { Text("Length") }
            Text("Length: \(value.wrappedValue.formatted())").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
    /// Digits and symbols stand out, as in the large letters of an item.
    private var colored: Text {
        Text(text.reduce(into: AttributedString()) { all, c in
            var one = AttributedString(String(c))
            one.foregroundColor = c.isNumber ? Color.mark : c.isLetter ? Color.primary : Color.orange
            all += one
        })
    }

    private func make() {
        model.touched()
        text = switch form {
        case .characters: randomPassword(length: Int(length), symbols: symbols)
        case .words: (try? PhoneVault.words()) ?? ""
        case .digits: Self.pin(Int(digits))
        }
    }
    static func pin(_ length: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<length).map { _ in String(Int.random(in: 0...9, using: &rng)) }.joined()
    }
    private func copy() {
        model.put(text)
        let made = text
        // It may be used somewhere and never saved.
        Task { await model.keepMade(made, site: "") }
    }
}
