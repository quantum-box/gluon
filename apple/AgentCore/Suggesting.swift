import Foundation
import GluonCore

/// The names that macOS may suggest, for the window to hand over. Decided here, so that no title can slip in.
extension Direct {
    func suggestions(_ session: UInt64, without quiet: Quiet) throws -> [Suggestion] {
        var all = [Suggestion](), sites = [String](), shown = Set<Data>()
        for i in try VaultClient(self).keptItems(.init(number: session)) where !i.damaged && !i.shelf.isAway && !quiet.contains(i.shelf.space) {
            shown.insert(i.id)
            for k in i.passkeys where !sites.contains(k.site) { sites.append(k.site) }
            // Only from these does the vault fill in pages.
            guard i.kind == .login else { continue }
            var seen = Set<String>()
            for s in i.sites {
                // Two saved addresses can be the same place.
                guard let origin = try origin(s.url), seen.insert(origin).inserted else { continue }
                let user = PromptText.clean(i.username)
                if i.hasSecret { all.append(.init(.password, site: origin, user: user, item: i.id)) }
                if i.hasCode { all.append(.init(.code, site: origin, user: user, item: i.id)) }
            }
        }
        for s in sites {
            all += try PasskeyFound.read(try call(.passkeyMatch, .of(.number(session), .text(s), .list([])))).filter({ shown.contains($0.id) }).map {
                .init(.passkey(credential: $0.credential, userHandle: $0.userHandle), site: s, user: PromptText.clean($0.user), item: $0.id)
            }
        }
        return all
    }
    /// Nil if it can match no page.
    private func origin(_ url: String) throws -> String? {
        let found = try Message(try call(.siteOrigin, .of(.text(url)))).list(0)
        guard found.count == 1, case .text(let o) = try found.value(0) else { return nil }
        return o
    }
    /// Those in a vault that the owner wants nothing filled in from.
    func quietItems(_ session: UInt64, _ quiet: Quiet) throws -> Set<Data> {
        quiet.isEmpty ? [] : Set(try VaultClient(self).shelves(.init(number: session)).filter { quiet.contains($0.value.space) }.keys)
    }
}
