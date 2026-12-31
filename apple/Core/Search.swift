import Foundation

/// Finds by name, user name, site, kind and tag, whatever the case, width or kana. What starts with it comes first.
/// Making the texts alike is the slow part, so it is done once for each list.
package struct Index {
    private let items: [(item: Item, name: String, all: String)]

    package init(_ items: [Item]) {
        self.items = items.map { i in
            let name = plain(i.name)
            // A word that is looked for has no line break in it, so it cannot run from one text into the next.
            let rest = i.damaged ? [L("damaged")] : [i.username, i.kind.name] + i.sites.map(\.url) + i.shelf.tags
            return (i, name, ([name] + rest.map(plain)).joined(separator: "\n"))
        }
    }

    package func found(_ search: String) -> [Item] {
        let whole = plain(search.trimmingCharacters(in: .whitespacesAndNewlines))
        let words = whole.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return items.map(\.item) }
        var ranks: [[Item]] = [[], [], []]
        for i in items where words.allSatisfy({ i.all.range(of: $0, options: .literal) != nil }) {
            let starts = i.name.split { !$0.isLetter && !$0.isNumber }.contains { $0.hasPrefix(words[0]) }
            ranks[i.name.hasPrefix(whole) ? 0 : starts ? 1 : 2].append(i.item)
        }
        return ranks.flatMap { $0 }
    }
}

private func plain(_ s: String) -> String {
    let folded = s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
    return (folded.applyingTransform(.hiraganaToKatakana, reverse: false) ?? folded).precomposedStringWithCanonicalMapping
}
