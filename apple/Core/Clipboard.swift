import AppKit

@MainActor public protocol Clipboard: AnyObject {
    func put(_ text: String, secret: Bool)
    /// Removes what we put there, unless something else was copied since.
    func clearOurs()
}

@MainActor public final class SystemClipboard: Clipboard {
    private let board: NSPasteboard
    private let keep: Duration
    private var ours: Int?

    public init(_ board: NSPasteboard = .general, keep: Duration = .seconds(60)) {
        (self.board, self.keep) = (board, keep)
    }

    public func put(_ text: String, secret: Bool) {
        // Not to the owner's other devices, and marked for clipboard histories to skip.
        board.prepareForNewContents(with: secret ? .currentHostOnly : [])
        board.setString(text, forType: .string)
        guard secret else { return ours = nil }
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        let mine = board.changeCount
        ours = mine
        Task { [weak self, keep] in
            try? await Task.sleep(for: keep)
            if self?.ours == mine { self?.clearOurs() }
        }
    }

    public func clearOurs() {
        if let ours, board.changeCount == ours { board.clearContents() }
        ours = nil
    }
}
