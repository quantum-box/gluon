import Foundation

extension AppModel {
    public func needsAttention(_ i: Item) -> Bool { !i.shelf.archived && (reviews[i.id] != nil || i.openSite != nil || i.rules.contains { $0.isEnding() }) }

    func isListed(_ i: Item) -> Bool { filter.lists(i, needsAttention: needsAttention) }
    public var tags: [String] { items.tags }

    /// Changes nothing that anybody else sees or that the item holds, so nothing is asked.
    public func arrangeAsked(_ item: Item, said: String? = nil, _ change: (inout Shelf) -> Void) async {
        var new = item.shelf
        change(&new)
        guard new != item.shelf else { return }
        let done = await asking.quietly { [self] in try await arrange(item, new) }
        if done, let said { asking.say(said) }
    }
    public func archiveAsked(_ item: Item) async {
        let away = !item.shelf.archived
        await arrangeAsked(item, said: away ? L("“\(item.shortName)” is in the archive now. It is no longer filled in anywhere") : L("“\(item.shortName)” is back among your items")) { $0.archived = away }
    }
    public func forgetEarlierAsked(_ item: Item) async {
        await asking(refused: L("Canceled. Nothing was changed")) { [self] in
            try await arrange(item, item.shelf, forgetting: true)
            return L("The earlier passwords were deleted")
        }
    }
}
