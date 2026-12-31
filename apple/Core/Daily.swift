import Foundation

/// What Return does for the selected item, and what its filled button says.
public enum MainAction: Equatable, Sendable {
    case copy(SecretPart), copyCode
    /// Is no secret, so the window puts it on the clipboard itself.
    case copyPublicKey
    case show(SecretPart)
}

/// The password that was copied last, while its code is what the owner needs next.
struct Copied: Equatable {
    let item: Data
    let until: Date
    /// Seen leaving for another app since, and coming back.
    var left = false, back = false
}

extension AppModel {
    static let kept = 60.0
    static var next: String { L("The password was copied. Next is the code") }

    /// The one place that decides it.
    public var main: MainAction? {
        guard let item = selected, !item.damaged else { return nil }
        if item.kind == .note, item.hasNotes { return revealed[.notes] == nil ? .show(.notes) : .copy(.notes) }
        if item.hasCode, !item.hasSecret || codeIsNext { return .copyCode }
        if item.publicKey != nil { return .copyPublicKey }
        return item.hasSecret ? .copy(.secret) : nil
    }
    var codeIsNext: Bool { copied.map { $0.back && $0.item == selection && now() < $0.until } ?? false }

    /// The secret an item is kept for. Its row has only the eye, because a button already copies it.
    public var mainSecret: SecretPart? {
        guard let item = selected, !item.damaged else { return nil }
        return item.kind == .note && item.hasNotes ? .notes : item.hasSecret ? .secret : nil
    }

    /// Up and down through what is found, also from the search field.
    public func move(by step: Int) {
        let all = shown
        guard !all.isEmpty else { return }
        guard let at = all.firstIndex(where: { $0.id == selection }) else { return selection = all[0].id }
        selection = all[min(max(at + step, 0), all.count - 1)].id
    }

    /// Why nothing can be saved now, or nil.
    public var readOnly: String? {
        switch status {
        case .interrupted: L("The change of keys stopped halfway. The vault still has its old keys, and nothing can be saved.")
        case .unconfirmed: L("The record of the latest state could not be updated. You can read everything, but nothing can be saved.")
        case .normal, .replaced: nil
        }
    }

    public func doMain() async {
        switch main {
        case .copy(let part): await copyAsked(part)
        case .copyCode: await copyCodeAsked()
        case .show(let part): await showAsked(part)
        case .copyPublicKey, nil: break
        }
    }

    public func copyAsked(_ part: SecretPart) async {
        guard let item = selected, item.has(part) else { return }
        await asking(refused: L("Canceled. Nothing was copied")) { [self] in
            copied = nil
            try await copy(part)
            if part == .secret, item.hasCode, selection == item.id { remember(item.id) }
            return clearsSoon(L("Copied: \(item.name(of: part)). It is removed from the clipboard after 60 seconds"))
        }
    }

    public func copyCodeAsked() async {
        guard let item = selected, item.hasCode else { return }
        await asking(refused: L("Canceled. Nothing was copied")) { [self] in
            let left = try await copyCode()
            copied = nil
            if let left, left < 5 { return clearsSoon(L("The code expires very soon. If it does not work, copy it again")) }
            return clearsSoon(L("The code was copied. It is removed from the clipboard after 60 seconds"))
        }
    }

    public func showAsked(_ part: SecretPart) async {
        await asking(refused: L("Canceled. Nothing was shown")) { [self] in
            try await reveal(part)
            return nil
        }
    }

    public func showCodeAsked() async {
        await asking(refused: L("Canceled. Nothing was shown")) { [self] in
            try await revealCode()
            return nil
        }
    }

    public func toggleMainSecret() async {
        guard let part = mainSecret else { return }
        if revealed[part] == nil { await showAsked(part) } else { hide(part) }
    }

    /// Something that is no secret, so the window put it on the clipboard itself. The password is no longer there.
    public func plainCopied(_ name: String? = nil) {
        copied = nil
        if let name { asking.say(L("Copied: \(name)")) } else { asking.clearDone() }
    }

    /// Asks nothing: whoever wants a rule gone must not have to prove who they are first.
    public func stopAsked(_ rule: Rule, of item: Item) async {
        guard !stopping, !settling else { return }
        stopping = true
        let gone = await asking.quietly(about: L("The rule “\(rule.shortName)” may still work.")) { [self] in try await remove(rule, from: item) }
        stopping = false
        guard gone, selection == item.id else { return }
        asking.say(L("The rule “\(rule.shortName)” was stopped. It no longer works"))
        settling = true
        try? await Task.sleep(for: readingTime)
        settling = false
    }

    /// The same rule for another 30 days. The agent asks with all of it, as for a new one.
    public func renewAsked(_ rule: Rule, of item: Item) async {
        guard !stopping, !settling else { return }
        await asking(refused: L("Canceled. Nothing was changed")) { [self] in
            try await allow(rule, for: item)
            return L("The rule “\(rule.shortName)” works for another \(Rule.days) days")
        }
    }

    public func deleteAsked(_ item: Item) async {
        await asking(refused: L("Canceled. Nothing was changed")) { [self] in
            try await delete(item)
            return nil
        }
    }

    /// The owner went to another app. A question of ours takes the keyboard too, but leads nowhere.
    public func left() { if !isAsked { copied?.left = true } }
    public func cameBack() {
        guard copied?.left == true, copied?.back == false else { return }
        copied?.back = true
        if codeIsNext { asking.say(Self.next) }
    }

    private func remember(_ item: Data) {
        let new = Copied(item: item, until: now().addingTimeInterval(Self.kept))
        copied = new
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.kept))
            guard let self, self.copied?.item == new.item, self.copied?.until == new.until else { return }
            self.copied = nil
            self.asking.clear(Self.next)
        }
    }

    /// The sentence is over when the text is gone.
    private func clearsSoon(_ text: String) -> String {
        Task { [weak asking] in
            try? await Task.sleep(for: .seconds(Self.kept))
            asking?.clear(text)
        }
        return text
    }
}
