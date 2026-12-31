import GluonCore
import SwiftUI

/// Every part that more than one screen uses. The colours are in the asset catalogue, with stronger ones for
/// Increase Contrast: `fill` behind white text, `mark` for links and symbols, `soft` for labels and
/// explanations (never `.secondary`), `warn`, `bad`, `strip` for the notice and `rule` for hairlines.
extension Color {
    static let page = Color(nsColor: .textBackgroundColor)
}

// MARK: Type

/// SwiftUI on the Mac ignores dynamicTypeSize, so the size comes from the app's own setting.
enum TextSize: String, CaseIterable, Identifiable {
    case normal, large, largest
    var id: Self { self }
    var zoom: CGFloat { switch self { case .normal: 1; case .large: 1.2; case .largest: 1.4 } }
    var name: String { switch self { case .normal: L("Standard"); case .large: L("Large"); case .largest: L("Extra Large") } }
    /// Of the whole window. Any smaller, and what is copied onto paper would not fit on one screen.
    var least: CGSize { switch self { case .normal: .init(width: 760, height: 480); case .large: .init(width: 800, height: 560); case .largest: .init(width: 900, height: 660) } }
}
extension EnvironmentValues {
    @Entry var zoom: CGFloat = 1
    /// The height of the window's contents, so that a sheet can stay inside.
    @Entry var room: CGFloat = 600
}

enum Style: CGFloat { case title = 22, code = 18, heading = 17, number = 15, body = 13, callout = 12, small = 11 }
private struct Styled: ViewModifier {
    @Environment(\.zoom) private var zoom
    let style: Style, weight: Font.Weight, mono: Bool
    func body(content: Content) -> some View {
        content.font(.system(size: (style.rawValue * zoom).rounded(), weight: weight, design: mono ? .monospaced : .default))
    }
}
extension View {
    /// For every field that takes a secret, a code or a key: no spelling, no corrections, no Writing Tools.
    func exact() -> some View { autocorrectionDisabled().writingToolsBehavior(.disabled) }
    func styled(_ s: Style, _ w: Font.Weight = .regular, mono: Bool = false) -> some View { modifier(Styled(style: s, weight: w, mono: mono)) }
    /// A sentence that explains. Wraps, never cut.
    func help() -> some View { styled(.callout).foregroundStyle(Color.soft).lineSpacing(2).fixedSize(horizontal: false, vertical: true) }
}
/// macOS's own small button, which would keep one size unless it is told.
struct FittedButton: PrimitiveButtonStyle {
    @Environment(\.zoom) private var zoom
    func makeBody(configuration c: Configuration) -> some View {
        Button(role: c.role, action: c.trigger) { c.label.styled(.body) }.buttonStyle(.bordered).controlSize(zoom >= 1.4 ? .extraLarge : zoom > 1 ? .large : .regular)
    }
}
/// A few choices beside each other. SwiftUI's own keeps small letters whatever it is told.
struct Segments<Value: Hashable>: NSViewRepresentable {
    let name: String; let all: [(Value, String)]; @Binding var value: Value
    @Environment(\.zoom) private var zoom
    final class Target: NSObject {
        var pick: (Int) -> Void = { _ in }
        @objc @MainActor func picked(_ s: NSSegmentedControl) { pick(s.selectedSegment) }
    }
    func makeCoordinator() -> Target { Target() }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let s = NSSegmentedControl(labels: all.map(\.1), trackingMode: .selectOne, target: context.coordinator, action: #selector(Target.picked))
        s.setAccessibilityLabel(name)
        return s
    }
    func updateNSView(_ s: NSSegmentedControl, context: Context) {
        context.coordinator.pick = { value = all[$0].0 }
        s.font = .systemFont(ofSize: 13 * zoom)
        s.controlSize = zoom > 1 ? .large : .regular
        s.isEnabled = context.environment.isEnabled
        s.selectedSegment = all.firstIndex { $0.0 == value } ?? -1
    }
    func sizeThatFits(_: ProposedViewSize, nsView s: NSSegmentedControl, context: Context) -> CGSize? { s.fittingSize }
}
/// One of several that are too many to stand beside each other.
struct Choices<Value: Hashable>: NSViewRepresentable {
    let name: String; let all: [(Value, String)]; @Binding var value: Value
    @Environment(\.zoom) private var zoom
    final class Target: NSObject {
        var pick: (Int) -> Void = { _ in }
        @objc @MainActor func picked(_ b: NSPopUpButton) { pick(b.indexOfSelectedItem) }
    }
    func makeCoordinator() -> Target { Target() }
    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.addItems(withTitles: all.map(\.1))
        (b.target, b.action) = (context.coordinator, #selector(Target.picked))
        b.setAccessibilityLabel(name)
        return b
    }
    func updateNSView(_ b: NSPopUpButton, context: Context) {
        context.coordinator.pick = { value = all[$0].0 }
        b.font = .systemFont(ofSize: 13 * zoom)
        b.controlSize = zoom > 1 ? .large : .regular
        b.isEnabled = context.environment.isEnabled
        b.selectItem(at: all.firstIndex { $0.0 == value } ?? -1)
    }
    func sizeThatFits(_: ProposedViewSize, nsView b: NSPopUpButton, context: Context) -> CGSize? { b.fittingSize }
}
struct Hairline: View { var body: some View { Rectangle().fill(Color.rule).frame(height: 1).accessibilityHidden(true) } }

// MARK: Notice

/// Stays until an expert has checked the encryption. No close button, no setting. Shown where secrets are kept or
/// put in: the window, the pages for a new or changed item, the import and what Safari shows for a passkey.
struct TrialNotice: View {
    @Environment(\.zoom) private var zoom
    @State private var explaining = false
    static var why: String { L("""
        Gluon’s encryption has not been checked by an expert yet. There may still be mistakes, and your data could leak or become impossible to open.

        Until that check is done, put in only a few secrets, and only ones that you could replace if they leaked. Keep them in 1Password too.

        Do not put in anything that is hard to replace or that leads to everything else, such as the passwords of your bank, your main email account, or 1Password itself.
        """) }
    var body: some View {
        VStack(spacing: 0) {
            Button { explaining = true } label: {
                HStack(spacing: 8) {
                    Text(L("Trial version")).fontWeight(.semibold)
                    Text(L("Only secrets you can replace. Keep 1Password too"))
                    HStack(spacing: 3) { Text(L("Reason")).underline(); Image(systemName: "chevron.down").imageScale(.small) }.accessibilityHidden(true)
                }
                .styled(.small).lineLimit(1).frame(maxWidth: .infinity).frame(height: 24 * zoom).contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityHint(L("Shows the reason"))
            .popover(isPresented: $explaining, arrowEdge: .bottom) {
                Text(Self.why).styled(.callout).lineSpacing(3).frame(width: 320 * zoom, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(16)
            }
            Hairline()
        }
        .background(Color.strip, ignoresSafeAreaEdges: [])
    }
}

// MARK: Buttons

/// Holding a key down, or the second click of a double click. By then another page may stand there, with
/// another meaning for the same button.
@MainActor var isRepeat: Bool {
    guard let e = NSApplication.shared.currentEvent else { return false }
    return switch e.type {
    case .keyDown: e.isARepeat
    case .leftMouseDown, .leftMouseUp: e.clickCount > 1
    default: false
    }
}

/// The one filled button of a screen. `key` is only drawn; the shortcut itself is set by the caller.
struct MainButton: View {
    @Environment(\.zoom) private var zoom
    let title: String; var symbol: String?; var key: String?; var wide = false; var busy = false
    var action: () -> Void = {}
    init(_ title: String, _ symbol: String? = nil, key: String? = nil, wide: Bool = false, busy: Bool = false, action: @escaping () -> Void = {}) {
        (self.title, self.symbol, self.key, self.wide, self.busy, self.action) = (title, symbol, key, wide, busy, action)
    }
    var body: some View {
        Button { if !isRepeat { action() } } label: {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) } else if let symbol { Image(systemName: symbol).frame(height: 14 * zoom) }
                Text(title).fontWeight(.medium)
                if let key { Text(key).accessibilityHidden(true) }
            }
            .styled(.body).frame(maxWidth: wide ? .infinity : nil)
        }
        .buttonStyle(.borderedProminent).tint(.fill).controlSize(zoom > 1 ? .extraLarge : .large).disabled(busy)
    }
}
struct SideButton: View {
    @Environment(\.zoom) private var zoom
    @Environment(\.isEnabled) private var enabled
    let title: String; var symbol: String?; var key: String?; var danger = false
    var action: () -> Void = {}
    init(_ title: String, _ symbol: String? = nil, key: String? = nil, danger: Bool = false, action: @escaping () -> Void = {}) {
        (self.title, self.symbol, self.key, self.danger, self.action) = (title, symbol, key, danger, action)
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol).frame(height: 14 * zoom) }
                Text(title)
                if let key { Text(key).foregroundStyle(Color.soft).accessibilityHidden(true) }
            }
            .styled(.body).foregroundStyle(danger ? Color.bad : .primary).opacity(enabled ? 1 : 0.4)
        }
        .buttonStyle(.bordered).tint(.primary).controlSize(zoom > 1 ? .extraLarge : .large)
    }
}
struct TextButton: View {
    let title: String; var action: () -> Void = {}
    init(_ title: String, action: @escaping () -> Void = {}) { (self.title, self.action) = (title, action) }
    var body: some View { Button(title, action: action).buttonStyle(.plain).foregroundStyle(Color.mark).contentShape(.rect) }
}
/// `label` names the field too: "パスワードを表示", not "表示".
struct IconButton: View {
    @Environment(\.zoom) private var zoom
    @Environment(\.isEnabled) private var enabled
    let symbol: String; let label: String; var action: () -> Void = {}
    init(_ symbol: String, _ label: String, action: @escaping () -> Void = {}) { (self.symbol, self.label, self.action) = (symbol, label, action) }
    var body: some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 14 * zoom)).frame(width: 26 * zoom, height: 22 * zoom).contentShape(.rect) }
            .buttonStyle(.plain).foregroundStyle(Color.soft).opacity(enabled ? 1 : 0.4).accessibilityLabel(label).help(label)
    }
}

// MARK: Rows

/// Label, value, action. The same three edges on every screen that shows something.
struct FieldRow<Value: View, Action: View>: View {
    @Environment(\.zoom) private var zoom
    let label: String; var last = false
    @ViewBuilder var value: Value
    @ViewBuilder var action: Action
    init(_ label: String, last: Bool = false, @ViewBuilder value: () -> Value, @ViewBuilder action: () -> Action = { EmptyView() }) {
        (self.label, self.last, self.value, self.action) = (label, last, value(), action())
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                // At the largest size the label goes above, or the value has no room.
                let layout = zoom >= 1.4 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
                layout {
                    Text(label).foregroundStyle(Color.soft).frame(width: zoom >= 1.4 ? nil : (112 * zoom).rounded(), alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    value.frame(maxWidth: .infinity, alignment: .leading)
                }
                if Action.self != EmptyView.self { HStack(spacing: 6) { action } }
            }
            .padding(.vertical, 10).frame(minHeight: 40 * zoom)
            if !last { Hairline() }
        }
        .accessibilityElement(children: .contain)
    }
}
struct Hidden: View {
    let name: String
    var body: some View { Text("••••••••••").foregroundStyle(Color.soft).accessibilityLabel(L("\(name), hidden")) }
}
/// Any text the owner stored. Wraps anywhere rather than hide its end, and is never made a link.
struct Stored: View {
    let text: String; var mono = false
    init(_ text: String, mono: Bool = false) { (self.text, self.mono) = (text, mono) }
    var body: some View { Text(verbatim: text).styled(.body, mono: mono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
}
/// The host is always shown whole; only the path may lose its middle.
struct SiteText: View {
    let host: String; var path = ""
    /// Where the browser extension may fill it. nil for a kind that is never filled in.
    var whole: Bool?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: host).fixedSize(horizontal: false, vertical: true)
            if !path.isEmpty { Text(verbatim: path).styled(.callout).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle).help(Text(verbatim: path)) }
            if let whole { Text(whole ? L("AutoFill works on the whole site") : L("AutoFill works only at this address")).help() }
        }
        .accessibilityElement(children: .combine)
    }
}
struct CodeText: View {
    @Environment(\.zoom) private var zoom
    let code: String; let left: Int; var period = 30
    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: code.prefix(code.count / 2) + " " + code.suffix(code.count - code.count / 2)).styled(.code, .medium).monospacedDigit().accessibilityLabel(code.map(String.init).joined(separator: " "))
            Circle().stroke(Color.rule, lineWidth: 2.5)
                .overlay { Circle().trim(from: 0, to: Double(left) / Double(period)).stroke(Color.mark, style: .init(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90)) }
                .frame(width: 14 * zoom, height: 14 * zoom).accessibilityHidden(true)
            Text(left < 5 ? L("Expires very soon") : L("\(left) seconds left")).styled(.callout).monospacedDigit().foregroundStyle(Color.soft)
        }
    }
}

// MARK: Telling what happened

/// Under the buttons of an item. Keeps its height, so nothing moves when it changes.
struct OutcomeLine: View {
    @Environment(\.zoom) private var zoom
    @Environment(\.accessibilityReduceMotion) private var still
    let outcome: Outcome
    /// The same line once more, where it can be seen. The other one tells VoiceOver and takes esc.
    var again = false
    var cancel: () -> Void = {}
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch outcome {
            case .none: Text(" ").accessibilityHidden(true)
            case .waiting: Image(systemName: "touchid"); Text(L("Waiting for you to confirm. Please answer in the window that appeared")); TextButton(L("Cancel"), action: cancel).keyboardShortcut(again ? nil : .cancelAction).padding(.leading, 6)
            case .done(let s): Group { Image(systemName: "checkmark"); Text(s) }.foregroundStyle(Color.mark)
            case .refused(let s): Group { Image(systemName: "xmark"); Text(s) }.foregroundStyle(Color.soft)
            case .failed(let s): Group { Image(systemName: "exclamationmark.triangle"); Text(s) }.foregroundStyle(Color.bad)
            }
        }
        .styled(.callout).fixedSize(horizontal: false, vertical: true).frame(minHeight: 32 * zoom, alignment: .leading)
        .animation(still ? nil : .easeInOut(duration: 0.15), value: outcome)
        // Also the one it begins with: most sheets show this line only when there is something to tell.
        .onChange(of: outcome, initial: true) { if !again, let spoken { announce(spoken) } }
    }
    private var spoken: String? {
        switch outcome {
        case .none: nil
        case .waiting: L("Waiting for you to confirm")
        case .done(let s), .refused(let s), .failed(let s): s
        }
    }
}
@MainActor func announce(_ text: String) { Speech.say(text) }
@MainActor enum Speech { static var say: (String) -> Void = { AccessibilityNotification.Announcement($0).post() } }
/// What failed, what is certain, what to do. Next to the button that failed.
struct Problem: View {
    let title: String; let detail: String; var color = Color.bad
    private var attempt = 0
    init(_ t: Trouble) {
        self.init(t.title, t.detail)
        attempt = t.attempt
    }
    /// `.warn` for something to know before it happens.
    init(_ title: String, _ detail: String, color: Color = .bad) { (self.title, self.detail, self.color) = (title, detail, color) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold).foregroundStyle(color)
                Text(detail).styled(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
        .onChange(of: [title, detail, "\(attempt)"], initial: true) { announce(sentences(title.ended, detail)) }
    }
}
/// One line about the whole vault, above the item.
struct Banner<Buttons: View>: View {
    let symbol: String; let text: String; var warns = true
    @ViewBuilder var buttons: Buttons
    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { words.fixedSize(); Spacer(minLength: 0); HStack(spacing: 8) { buttons } }
                HStack(spacing: 12) { words; Spacer(minLength: 0); HStack(spacing: 8) { buttons }.fixedSize() }
            }
            .buttonStyle(FittedButton()).tint(.primary)
            .padding(.horizontal, 24).padding(.vertical, 9)
            Hairline()
        }
    }
    private var words: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(warns ? Color.warn : .mark)
            Text(text).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }.styled(.callout)
    }
}
struct Facts: View {
    @Environment(\.zoom) private var zoom
    let rows: [(String, String)]
    init(_ rows: [(String, String)]) { self.rows = rows }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rows, id: \.0) { a, b in
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text(a).foregroundStyle(Color.soft).frame(width: 96 * zoom, alignment: .leading)
                    Text(b).lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}
/// Another way out, with what it costs. The whole row is the button.
struct Way: View {
    let title: String; let cost: String; var action: () -> Void = {}
    init(_ title: String, _ cost: String, action: @escaping () -> Void = {}) { (self.title, self.cost, self.action) = (title, cost, action) }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) { Text(title); Text(cost).help() }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(Color.soft)
                }.padding(.vertical, 8).contentShape(.rect)
                Hairline()
            }
        }.buttonStyle(.plain)
    }
}
/// Nothing to show here, and what to do about it.
struct Nothing<Buttons: View>: View {
    var symbol: String?; let title: String; let detail: String
    @ViewBuilder var buttons: Buttons
    init(_ symbol: String? = nil, _ title: String, _ detail: String, @ViewBuilder buttons: () -> Buttons = { EmptyView() }) {
        (self.symbol, self.title, self.detail, self.buttons) = (symbol, title, detail, buttons())
    }
    var body: some View {
        VStack(spacing: 8) {
            if let symbol { Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(Color.soft).padding(.bottom, 4).accessibilityHidden(true) }
            Text(title).styled(.heading, .semibold)
            Text(detail).foregroundStyle(Color.soft).lineSpacing(3)
            VStack(spacing: 12) { buttons }.padding(.top, 12)
        }
        .multilineTextAlignment(.center).padding(24).frame(maxWidth: 420).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.page)
    }
}

// MARK: Input

/// Not in the same turn: the field that gives the keyboard up is still going, and would take it along.
@MainActor func soon(_ focus: () -> Void) async {
    try? await Task.sleep(for: .milliseconds(50))
    focus()
}

struct SecretField: View {
    let prompt: String; @Binding var text: String; var mono = false
    /// Read by VoiceOver where the prompt is no name.
    var name: String?
    /// Given by whoever has to show or hide it from outside.
    var shown: Binding<Bool>?
    /// Takes the keyboard when it appears, and again when it may be used again.
    var first = false
    var submit: () -> Void = {}
    @State private var own = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled
    private var visible: Bool { shown?.wrappedValue ?? own }
    var body: some View {
        HStack(spacing: 6) {
            Group { if visible { TextField(prompt, text: $text) } else { SecureField(prompt, text: $text) } }
                .textFieldStyle(.roundedBorder).controlSize(.large).styled(.body, mono: visible || mono).exact()
                .focused($focused).onSubmit { if !isRepeat { submit() } }.accessibilityLabel(name ?? prompt)
            IconButton(visible ? "eye.slash" : "eye", visible ? L("Hide what is typed") : L("Show what is typed")) {
                let was = focused
                if let shown { shown.wrappedValue.toggle() } else { own.toggle() }
                if was, !first { again() }
            }
        }
        .onChange(of: visible) { if first { again() } } // also when it was changed from outside
        .task { if first { await soon { focused = true } } }
        .onChange(of: enabled) { if enabled, first { focused = true } }
    }
    /// It is another field now.
    private func again() {
        Task {
            await soon { focused = true }
            await soon { caretToEnd() }
        }
    }
}
/// A field that gets the keyboard selects everything in it, and the next key would replace it all, for good.
@MainActor func caretToEnd() {
    guard let editor = NSApplication.shared.keyWindow?.firstResponder as? NSTextView else { return }
    editor.setSelectedRange(.init(location: (editor.string as NSString).length, length: 0))
}
/// The groups of a code, to copy onto paper. Equal cells, read across.
struct PaperGrid: View {
    @Environment(\.zoom) private var zoom
    let parts: [String]; let wide: Int; let lead: (String, String)
    /// Fewer at the largest size, so nothing is cut or shrunk.
    private var columns: Int { zoom >= 1.4 && wide > 3 ? 3 : wide }
    init(parts: [String], columns: Int, lead: (String, String)) { (self.parts, self.wide, self.lead) = (parts, columns, lead) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) { Text(lead.0).styled(.number, .medium, mono: true); Text(lead.1).help(); Spacer() }.padding(.horizontal, 14).frame(height: 40 * zoom)
            Hairline()
            ForEach(0..<(parts.count + columns - 1) / columns, id: \.self) { r in
                if r > 0 { Hairline() }
                HStack(spacing: 0) {
                    ForEach(0..<columns, id: \.self) { c in
                        let i = r * columns + c
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if i < parts.count {
                                Text("\(i + 1)").styled(.callout).monospacedDigit().foregroundStyle(Color.soft).frame(width: 16 * zoom, alignment: .trailing)
                                Text(verbatim: parts[i]).styled(.number, .medium, mono: true).lineLimit(1).minimumScaleFactor(0.8)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 10).frame(height: 42 * zoom).frame(maxWidth: .infinity)
                        .overlay(alignment: .leading) { if c > 0 { Rectangle().fill(Color.rule).frame(width: 1) } }
                    }
                }
            }
        }
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.rule) }
        .textSelection(.disabled)
    }
}

// MARK: Frames

/// Every long job: where you are, one thing to do, what happens if you stop, buttons in the same corner.
struct StepWindow<Content: View, Buttons: View>: View {
    @Environment(\.zoom) private var zoom
    @AccessibilityFocusState private var onTitle: Bool
    let job: String; let steps: [String]; let now: Int; let title: String; let detail: String
    /// nil once there is nothing left to stop.
    let stop: String?
    /// For a step that the agent asks the owner about.
    var asking: Asking?
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons
    private var ifStopped: Text { Text(L("If you stop here")).bold() }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(job).fontWeight(.semibold).padding(.bottom, 10).padding(.leading, 10)
                ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                    HStack(spacing: 8) {
                        Group { if i < now { Image(systemName: "checkmark").foregroundStyle(Color.mark) } else { Text("\(i + 1)").monospacedDigit() } }.frame(width: 18 * zoom)
                        Text(s).fontWeight(i == now ? .semibold : .regular).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(i == now ? Color.primary : .soft)
                    .padding(.horizontal, 8).frame(minHeight: 32 * zoom)
                    .background(i == now ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 7))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("Step \(i + 1) of \(steps.count), \(s), \(i < now ? L("Done") : i == now ? L("Current") : L("Not done"))"))
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.top, 28).frame(width: min(200 * zoom, 220))
            Rectangle().fill(Color.rule).frame(width: 1)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title).styled(.title, .semibold).accessibilityAddTraits(.isHeader).accessibilityFocused($onTitle)
                        if !detail.isEmpty { Text(detail).foregroundStyle(Color.soft).lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.top, 6) }
                        content.padding(.top, 20)
                    }
                    .frame(maxWidth: 520 * zoom, alignment: .leading).padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Hairline()
                VStack(alignment: .leading, spacing: 12) {
                    if let stop {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "pause.circle").foregroundStyle(Color.soft)
                            Text("\(ifStopped)\(gap)\(stop)").lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        }.styled(.callout).accessibilityElement(children: .combine)
                    }
                    if let asking, asking.outcome != .none { OutcomeLine(outcome: asking.outcome) { asking.stop() } }
                    HStack(spacing: 10) { buttons }
                }
                .frame(maxWidth: 520 * zoom, alignment: .leading).padding(.horizontal, 32).padding(.top, 12).padding(.bottom, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.page)
        }
        .task { onTitle = true }
    }
}
/// A page for when the vault cannot be shown: what happened, what is certain, what to do.
struct TroublePage<Content: View>: View {
    let symbol: String; let title: String; let facts: [(String, String)]
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) { Image(systemName: symbol).foregroundStyle(Color.warn); Text(title) }.styled(.title, .semibold).accessibilityAddTraits(.isHeader)
                Facts(facts).padding(.top, 18)
                content
            }
            .frame(width: 580, alignment: .leading).padding(.vertical, 28).frame(maxWidth: .infinity)
        }
        .background(Color.page)
    }
}
/// A sheet: title, content that scrolls, what became of it and buttons that do not.
struct SheetPage<Content: View, Buttons: View, Told: View>: View {
    @Environment(\.zoom) private var zoom
    @Environment(\.room) private var room
    let title: String; var width: CGFloat = 580; var note = ""; var takesSecrets = false
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons
    @ViewBuilder var told: Told
    @State private var height: CGFloat = 0
    @State private var below: CGFloat = 0
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { Text(verbatim: title).styled(.heading, .semibold).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader); content }
                    .padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            // As tall as what is in it, but never taller than the window it belongs to.
            .frame(height: min(max(height, 120), max(room - (takesSecrets ? 130 : 100) * zoom - below, 200)))
            Hairline()
            if takesSecrets { TrialNotice() }
            VStack(alignment: .leading, spacing: 10) { told }.padding(.horizontal, 24).frame(maxWidth: .infinity, alignment: .leading).padding(.top, below > 0 ? 12 : 0)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { below = $0 }
            HStack(spacing: 10) { Text(note).help(); Spacer(minLength: 8); HStack(spacing: 10) { buttons }.fixedSize() }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: width).styled(.body)
    }
}
extension SheetPage where Told == EmptyView {
    init(title: String, width: CGFloat = 580, note: String = "", takesSecrets: Bool = false, @ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> Buttons) {
        self.init(title: title, width: width, note: note, takesSecrets: takesSecrets, content: content, buttons: buttons, told: { EmptyView() })
    }
}
/// Before something that cannot be taken back, or that throws away work. Return and esc both do the safe thing.
struct AskPage: View {
    let title: String; let text: String; var danger: String; var dangerous = true; let safe: String
    let act: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title).styled(.body, .bold).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Text(verbatim: text).styled(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                SideButton(danger, danger: dangerous) { dismiss(); act() }
                MainButton(safe, key: "↩") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(.top, 6)
        }
        .padding(20).frame(width: 340).styled(.body)
        .background { Button("") { dismiss() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }
}

// MARK: Mark

/// The keyhole that is there only where the two halves meet. Also the app icon.
struct Mark: View {
    let size: CGFloat
    private static let deep = Color(red: 0x17 / 255, green: 0x65 / 255, blue: 0x5F / 255), pale = Color(red: 0xDD / 255, green: 0xEF / 255, blue: 0xEB / 255)
    private struct Hole: Shape {
        let small: Bool
        func path(in r: CGRect) -> Path {
            // Below 32 pt the hole is larger, or it closes up.
            let k = small ? 1.3 : 1, u = r.width / 100
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { .init(x: r.midX + (x - 50) * k * u, y: r.midY + (y - 50) * k * u) }
            var a = Path(ellipseIn: CGRect(origin: p(36, 23), size: .init(width: 28 * k * u, height: 28 * k * u)))
            a.move(to: p(45, 44)); a.addLine(to: p(55, 44)); a.addLine(to: p(61, 77)); a.addLine(to: p(39, 77)); a.closeSubpath()
            return a
        }
    }
    private struct Side: Shape { func path(in r: CGRect) -> Path { Path(CGRect(x: r.midX, y: r.minY, width: r.width / 2, height: r.height)) } }
    var body: some View {
        let hole = Hole(small: size <= 32)
        ZStack {
            Rectangle().fill(Self.deep)
            hole.fill(Self.pale)
            ZStack { Rectangle().fill(Self.pale); hole.fill(Self.deep) }.clipShape(Side())
        }
        .frame(width: size, height: size).clipShape(.rect(cornerRadius: size * 0.225, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).strokeBorder(.black.opacity(0.12), lineWidth: size > 32 ? 1 : 0.5) }
        .accessibilityHidden(true)
    }
}
