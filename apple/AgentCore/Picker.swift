import AppKit

/// The same colours as in the window, whose catalogue the agent does not have.
private extension NSColor {
    private static func pair(_ light: Int, _ dark: Int, more: (Int, Int)) -> NSColor {
        NSColor(name: nil) { look in
            let hex = switch look.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
            case .darkAqua?: dark
            case .accessibilityHighContrastAqua?: more.0
            case .accessibilityHighContrastDarkAqua?: more.1
            default: light
            }
            return NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
    }
    static let fill = pair(0x17655F, 0x23756D, more: (0x0E4A45, 0x1A5E57))
    static let soft = pair(0x5C6361, 0xA9B0AE, more: (0x2B302E, 0xE0E4E3))
    static let strip = pair(0xFFF1CC, 0x3D3115, more: (0xFFF1CC, 0x3D3115))
    static let rule = pair(0xDDE0DF, 0x3A3D3C, more: (0x6B716F, 0x9AA09E))
}

/// A small window of the agent, where the owner chooses between items that fit the same page. It is ours
/// and not the browser's, so that no page or extension learns which items there are.
@MainActor final class Picker: NSObject, NSWindowDelegate {
    let panel: NSPanel
    let names = NSPopUpButton()
    let next = NSButton(title: "次へ", target: nil, action: nil)
    let stop = NSButton(title: "やめる", target: nil, action: nil)
    private var waiting: CheckedContinuation<Int, any Error>?
    private var ended = false

    init(_ text: String, _ choices: [String]) {
        // The browser stays in front, also in full screen, and this lies above it.
        panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        for c in choices { names.menu?.addItem(NSMenuItem(title: c, action: nil, keyEquivalent: "")) } // `addItem(withTitle:)` drops one of two equal names
        names.setAccessibilityLabel("入力する項目")
        let title = NSTextField(wrappingLabelWithString: text)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let note = NSTextField(wrappingLabelWithString: "選んだ後に、本人確認をします。")
        (note.font, note.textColor) = (.systemFont(ofSize: 12), .soft)
        (next.target, next.action, next.keyEquivalent, next.bezelColor) = (self, #selector(choose), "\r", .fill)
        (stop.target, stop.action, stop.keyEquivalent) = (self, #selector(refuse), "\u{1b}")
        if #available(macOS 26, *) { next.tintProminence = .primary }
        for b in [names, next, stop] { b.controlSize = .large }
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [gap, stop, next])
        let middle = NSStackView(views: [title, names, note, buttons])
        (middle.orientation, middle.alignment, middle.spacing) = (.vertical, .leading, 12)
        middle.setCustomSpacing(18, after: note)
        middle.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 18, right: 24)
        for v in [title, names, note, buttons] { v.widthAnchor.constraint(equalToConstant: 420).isActive = true }
        let all = NSStackView(views: [Self.notice(), middle])
        (all.orientation, all.alignment, all.spacing) = (.vertical, .leading, 0)
        all.views[0].widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true
        (panel.title, panel.contentView, panel.delegate) = ("Gluon", all, self)
        (panel.level, panel.collectionBehavior) = (.modalPanel, [.canJoinAllSpaces, .fullScreenAuxiliary])
        (panel.hidesOnDeactivate, panel.isReleasedWhenClosed) = (false, false) // the agent is never the active app
        panel.sharingType = .none
        panel.setContentSize(all.fittingSize)
    }

    /// As in every window until the build that may hold real passwords.
    private static func notice() -> NSView {
        let text = NSMutableAttributedString(string: "ダミー専用", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold)])
        text.append(NSAttributedString(string: "  本物のパスワードは入れないでください", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
        text.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: text.length))
        let words = NSTextField(labelWithAttributedString: text)
        let strip = NSBox()
        (strip.boxType, strip.borderWidth, strip.fillColor, strip.titlePosition) = (.custom, 0, .strip, .noTitle)
        let line = NSBox()
        (line.boxType, line.borderWidth, line.fillColor) = (.custom, 0, .rule)
        for v in [words, line] {
            v.translatesAutoresizingMaskIntoConstraints = false
            strip.addSubview(v)
        }
        NSLayoutConstraint.activate([
            strip.heightAnchor.constraint(equalToConstant: 28), line.heightAnchor.constraint(equalToConstant: 1),
            words.centerXAnchor.constraint(equalTo: strip.centerXAnchor), words.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            line.leadingAnchor.constraint(equalTo: strip.leadingAnchor), line.trailingAnchor.constraint(equalTo: strip.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: strip.bottomAnchor),
        ])
        return strip
    }

    func ask(show: Bool = true) async throws -> Int {
        try await withCheckedThrowingContinuation {
            guard !ended else { return $0.resume(throwing: PromptEnd.withdrawn) }
            waiting = $0
            guard show else { return }
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
        }
    }

    func end(_ result: Result<Int, PromptEnd>) {
        guard !ended else { return }
        ended = true
        names.menu?.cancelTracking() // an open list would stay without its window
        panel.close()
        waiting?.resume(with: result.mapError { $0 as any Error })
        waiting = nil
    }

    @objc private func choose() { end(.success(names.indexOfSelectedItem)) }
    @objc private func refuse() { end(.failure(.cancelled)) }
    func windowWillClose(_ n: Notification) { refuse() }
}
