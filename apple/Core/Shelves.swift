import Foundation

extension AppModel {
    public func needsAttention(_ i: Item) -> Bool { !i.shelf.isAway && (reviews[i.id]?.needsAttention == true || i.openSite != nil || i.rules.contains { $0.isEnding() }) }

    func isListed(_ i: Item) -> Bool { filter.lists(i, lacksCode: { reviews[$0.id]?.lacksCode == true }, needsAttention: needsAttention) }
    public var tags: [String] { items.tags }
    public var spaces: [String] { items.spaces }
    /// Those of the owner's own in a space that the person does not have yet.
    public func shareable(in space: String, with person: Data) -> [Data] {
        let all = sharing
        return items.filter { i in
            i.shelf.space == space && !i.shelf.isAway && !i.damaged && all.received(i.id) == nil && !all.given.contains { $0.item == i.id && $0.person == person }
        }.map(\.id)
    }
    /// Changes only what this Mac offers by itself, so nothing is asked.
    public func setQuiet(_ space: String, _ on: Bool) async {
        await asking.quietly { [self] in try await keepQuiet(space, on) }
        await refreshQuiet()
    }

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
            return L("What was there before is deleted")
        }
    }
    /// Asks nothing, because it can be taken out again.
    public func trashAsked(_ item: Item) async {
        let away = item.shelf.trashed == nil
        let shared = away && !sharing.given(item.id).isEmpty ? L("The people you share it with no longer see it.") : ""
        await arrangeAsked(item, said: away ? sentences(L("“\(item.shortName)” is in the trash. It is deleted for good after \(Shelf.daysInTrash) days."), shared) : L("“\(item.shortName)” is back among your items")) { $0.trashed = away ? .now : nil }
    }
    public var trash: [Item] { items.filter { $0.shelf.trashed != nil } }
    public func emptyTrashAsked() async {
        await asking(refused: L("Canceled. Nothing was deleted")) { [self] in
            try await emptyTrash()
            return L("The trash is empty")
        }
    }
    public func addFileAsked(_ item: Item, _ file: URL) async {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.size] as? Int) ?? 0
        await asking(refused: L("Canceled. Nothing was changed")) { [self] in
            guard size <= ItemFile.most else { throw Failure.fileTooLarge }
            do { try await addFile(item, file) } catch Failure.resourceLimit { throw Failure.fileTooLarge }
            return L("“\(file.lastPathComponent.visible.short(40))” is in the vault now. The original is still where it was, not encrypted")
        }
    }
    public func saveFileAsked(_ item: Item, _ file: ItemFile, to place: URL) async {
        await asking(refused: L("Canceled. Nothing was saved")) { [self] in
            try await saveFile(item, file, to: place)
            return L("Saved. That copy is not encrypted")
        }
    }
    public func removeFileAsked(_ item: Item, _ file: ItemFile) async {
        await asking(refused: L("Canceled. Nothing was deleted")) { [self] in
            try await removeFile(item, file)
            return L("The file is deleted")
        }
    }
    /// Opens the new one.
    public func duplicateAsked(_ item: Item) async {
        let title = L("\(item.title) copy")
        await asking.quietly { [self] in try await duplicate(item, title: title.utf8.count > 200 ? item.title : title) }
    }
}
