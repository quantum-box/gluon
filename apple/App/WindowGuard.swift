import AppKit
import SwiftUI

extension View {
    /// For the contents of every window and sheet, because each one is a window of its own. Asks macOS to keep
    /// it out of screenshots, recordings and shared screens, which newer recorders may ignore. Keeps nothing
    /// typed in it for undo, and lets no part of macOS correct, complete or check it.
    func guarded(closed: @escaping @MainActor () -> Void = {}) -> some View { background(Guard(closed: closed)) }
}

extension View {
    /// For a sheet in which nothing is lost. macOS lets no app quit while a sheet is open, unless that sheet allows it.
    func quittable(_ yes: Bool = true) -> some View { background(Quittable(yes: yes)) }
}

private struct Quittable: NSViewRepresentable {
    let yes: Bool
    func makeNSView(context: Context) -> QuittableView { QuittableView() }
    func updateNSView(_ view: QuittableView, context: Context) { view.yes = yes }
}

private final class QuittableView: NSView {
    var yes = false { didSet { tell() } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tell()
    }
    private func tell() { window?.preventsApplicationTerminationWhenModal = !yes }
}

private struct Guard: NSViewRepresentable {
    let closed: @MainActor () -> Void
    func makeNSView(context: Context) -> WindowGuard { WindowGuard() }
    func updateNSView(_ view: WindowGuard, context: Context) { view.closed = closed }
}

final class WindowGuard: NSView {
    var closed: @MainActor () -> Void = {}
    private var watching: NSKeyValueObservation?

    override func viewWillMove(toWindow new: NSWindow?) {
        super.viewWillMove(toWindow: new)
        watching = nil
        NotificationCenter.default.removeObserver(self)
        guard let new else { return }
        new.sharingType = .none
        NotificationCenter.default.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: new)
        // Before the first key reaches it.
        watching = new.observe(\.firstResponder, options: [.initial, .new]) { window, _ in
            MainActor.assumeIsolated { (window.firstResponder as? NSTextView)?.keepNothing() }
        }
    }
    @objc private func willClose() { closed() }
}

extension NSTextView {
    func keepNothing() {
        allowsUndo = false
        // One that changes "--" would break a key.
        (isAutomaticDashSubstitutionEnabled, isAutomaticQuoteSubstitutionEnabled, isAutomaticTextReplacementEnabled) = (false, false, false)
        (isAutomaticSpellingCorrectionEnabled, isContinuousSpellCheckingEnabled, isGrammarCheckingEnabled) = (false, false, false)
        (isAutomaticDataDetectionEnabled, isAutomaticLinkDetectionEnabled, isAutomaticTextCompletionEnabled) = (false, false, false)
        inlinePredictionType = .no
        writingToolsBehavior = .none
    }
}

/// Hides every sheet at once. SwiftUI takes them away too, but not in one frame.
@MainActor func hideSheets() { for w in NSApplication.shared.windows where w.sheetParent != nil { w.alphaValue = 0 } }
