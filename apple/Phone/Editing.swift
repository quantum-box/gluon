import Foundation
import GluonCore
import Observation

/// What the owner is typing. It stays while the app is off the screen, at most as long as an open vault would stay
/// open, because they often have to look something up in another app.
@MainActor @Observable final class Editing: Identifiable {
    enum Part { case secret, code, notes }

    /// Nil for a new one.
    let item: Item?
    let start: Draft
    var draft: Draft
    /// What is changed or added, and not only kept.
    var opened: Set<Part> = []
    /// The password that was made here last. If something else stands there, the owner typed it.
    var made: String?
    var problem: String?
    /// Another device was first.
    var conflict = false
    var saving = false
    /// When the app was locked, if it is.
    @ObservationIgnored var left: Date?
    /// One for all tries, so that nothing is added twice.
    @ObservationIgnored let request = UUID()
    /// What was put in as the name last.
    @ObservationIgnored private var siteName = ""

    init(_ item: Item? = nil) {
        var draft = item.map(Draft.init) ?? Draft()
        if item == nil { draft.addresses = [.init()] }
        (self.item, start, self.draft) = (item, draft, draft)
    }

    var changed: Bool { draft != start }

    /// Nobody types the beginning on a phone.
    func completeSites() {
        for i in draft.addresses.indices { draft.addresses[i].site.url = Self.complete(draft.addresses[i].site.url) }
    }
    private static func complete(_ typed: String) -> String {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t.contains(":") && !t.contains(".") || t.contains("://") ? t : "https://" + t
    }
    /// Until the owner types a name.
    func nameAfterSite() {
        var d = draft
        guard !d.addresses.isEmpty else { return }
        d.addresses[0].site.url = Self.complete(d.addresses[0].site.url)
        d.nameAfterSite(replacing: siteName)
        guard d.title != draft.title else { return }
        (draft.title, siteName) = (d.title, d.title)
    }
}
