import Foundation
import Observation

/// The small search that opens from any app. Has its own search and selection, so the window stays as it was.
@MainActor @Observable
public final class Quick {
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored public let asking: Asking
    public var search = "" {
        didSet {
            guard search != oldValue else { return }
            look()
            selection = found.first?.id
        }
    }
    /// Without a search: what was used last comes first, and then the favorites.
    public private(set) var found: [Item] = []
    public var selection: Data? { didSet { if selection != oldValue { asking.forget() } } }
    /// Only in memory, and gone with a lock.
    @ObservationIgnored private var used: [Data] = []
    private static let most = 5
    private var copied: Copied?

    init(_ model: AppModel) { (self.model, asking) = (model, model.newAsking()) }

    public var selected: Item? { found.first { $0.id == selection } }

    /// Every time it comes onto the screen. Right after a password, its code is what the owner needs next.
    public func begin() {
        search = ""
        look()
        asking.forget()
        if let c = copied, model.now() < c.until, found.contains(where: { $0.id == c.item }) {
            selection = c.item
            asking.say(AppModel.next)
        } else {
            copied = nil
            selection = found.first?.id
        }
    }

    /// As `AppModel.main`, but nothing is ever shown here.
    public var main: MainAction? {
        guard let item = selected, !item.damaged else { return nil }
        if item.kind == .note, item.hasNotes { return .copy(.notes) }
        if item.hasCode, !item.hasSecret || copied.map({ $0.item == item.id && model.now() < $0.until }) == true { return .copyCode }
        if item.publicKey != nil { return .copyPublicKey }
        return item.hasSecret ? .copy(.secret) : nil
    }

    public func move(by step: Int) {
        guard let at = found.firstIndex(where: { $0.id == selection }) else { return selection = found.first?.id }
        selection = found[min(max(at + step, 0), found.count - 1)].id
    }

    /// Returns whether it is on the clipboard now, so that the search can go.
    public func copy(_ part: SecretPart) async -> Bool {
        guard let item = selected, item.has(part) else { return false }
        return await ask { [self] in
            copied = nil
            try await model.copy(part, of: item)
            if part == .secret, item.hasCode { copied = Copied(item: item.id, until: model.now().addingTimeInterval(AppModel.kept)) }
            use(item)
            return L("Copied: \(item.name(of: part)). It is removed from the clipboard after 60 seconds")
        }
    }
    public func copyCode() async -> Bool {
        guard let item = selected, item.hasCode else { return false }
        return await ask { [self] in
            _ = try await model.copyCode(of: item)
            copied = nil
            use(item)
            return L("The code was copied. It is removed from the clipboard after 60 seconds")
        }
    }
    private func ask(_ work: @escaping @MainActor () async throws -> String?) async -> Bool {
        guard !asking.waiting else { return false }
        await asking(refused: L("Canceled. Nothing was copied"), work)
        if case .done = asking.outcome { return true }
        return false
    }

    /// Also for what is no secret, which the window puts on the clipboard or opens itself.
    public func use(_ item: Item) { used = Array(([item.id] + used.filter { $0 != item.id }).prefix(Self.most)) }

    func look() {
        let all = model.found(search).filter { !$0.shelf.archived }
        guard search.isEmpty else { return found = all }
        let first = used.compactMap { id in all.first { $0.id == id } }
        let rest = all.filter { !used.contains($0.id) }
        found = first + rest.filter(\.shelf.favorite) + rest.filter { !$0.shelf.favorite }
    }
    func forget() {
        asking.forget()
        (used, copied, search, selection) = ([], nil, "", nil)
        look()
    }
}
