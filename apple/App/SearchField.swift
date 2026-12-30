import AppKit
import GluonCore
import SwiftUI

/// Finds items, and moves through them without leaving the keyboard. AppKit's own field, because its commands
/// come only after the input method has had the key: the Return that ends a conversion is none.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let size: CGFloat
    /// Takes the keyboard whenever this changes, and when it appears.
    let calls: Int
    var focused: (Bool) -> Void = { _ in }
    var move: (Int) -> Void = { _ in }
    var submit: () -> Void = {}
    var cancel: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let f = Field()
        f.delegate = context.coordinator
        (f.isBordered, f.drawsBackground, f.focusRingType) = (false, false, .none)
        f.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.isAutomaticTextCompletionEnabled = false
        f.placeholderString = L("Search")
        f.setAccessibilityLabel(L("Search"))
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return f
    }
    func updateNSView(_ f: Field, context: Context) {
        let c = context.coordinator
        c.parent = self
        f.focusChanged = { [weak c] in c?.parent.focused($0) }
        f.font = .systemFont(ofSize: size)
        // Never into the middle of a conversion.
        if f.stringValue != text, !f.converting { f.stringValue = text }
        if c.calls != calls {
            c.calls = calls
            DispatchQueue.main.async { f.window?.makeFirstResponder(f) }
        }
    }

    final class Field: NSTextField {
        var focusChanged: (Bool) -> Void = { _ in }
        var converting: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() ?? false }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in if let self { self.window?.makeFirstResponder(self) } }
        }
        override func becomeFirstResponder() -> Bool {
            let yes = super.becomeFirstResponder()
            if yes { DispatchQueue.main.async { [weak self] in self?.focusChanged(true) } }
            return yes
        }
        override func textDidEndEditing(_ n: Notification) {
            super.textDidEndEditing(n)
            DispatchQueue.main.async { [weak self] in if let self { self.focusChanged(self.currentEditor() != nil) } }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SearchField
        fileprivate var calls = 0
        /// The event that last changed the text, or was used for a conversion.
        private var changedBy: NSEvent?
        init(_ parent: SearchField) { (self.parent, calls) = (parent, parent.calls) }

        func controlTextDidChange(_ n: Notification) {
            changedBy = NSApplication.shared.currentEvent
            if let f = n.object as? NSTextField { parent.text = f.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            let event = NSApplication.shared.currentEvent
            let key = event?.type == .keyDown ? event : nil
            // Some input methods end a conversion and pass the same key on.
            guard !textView.hasMarkedText(), key == nil || key !== changedBy else { return true }
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                if key?.isARepeat != true { parent.submit() }
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
