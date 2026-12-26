import AppKit

/// A small window of the agent, where the owner chooses between items that fit the same page. It is ours
/// and not the browser's, so that no page or extension learns which items there are.
@MainActor final class Picker: NSObject, NSWindowDelegate {
    let panel: NSPanel
    let names = NSPopUpButton()
    let next = NSButton(title: "次へ", target: nil, action: nil)
    let stop = NSButton(title: "キャンセル", target: nil, action: nil)
    private var waiting: CheckedContinuation<Int, any Error>?
    private var ended = false

    init(_ text: String, _ choices: [String]) {
        // The browser stays in front, also in full screen, and this lies above it.
        panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        for c in choices { names.menu?.addItem(NSMenuItem(title: c, action: nil, keyEquivalent: "")) } // `addItem(withTitle:)` drops one of two equal names
        let label = NSTextField(wrappingLabelWithString: text)
        (next.target, next.action, next.keyEquivalent) = (self, #selector(choose), "\r")
        (stop.target, stop.action, stop.keyEquivalent) = (self, #selector(refuse), "\u{1b}")
        let buttons = NSStackView(views: [stop, next])
        let all = NSStackView(views: [label, names, buttons])
        (all.orientation, all.alignment, all.spacing) = (.vertical, .trailing, 16)
        all.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for v in [label, names] { v.widthAnchor.constraint(equalToConstant: 420).isActive = true }
        (panel.title, panel.contentView, panel.delegate) = ("Gluon", all, self)
        (panel.level, panel.collectionBehavior) = (.modalPanel, [.canJoinAllSpaces, .fullScreenAuxiliary])
        (panel.hidesOnDeactivate, panel.isReleasedWhenClosed) = (false, false) // the agent is never the active app
        panel.sharingType = .none
        panel.setContentSize(all.fittingSize)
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
