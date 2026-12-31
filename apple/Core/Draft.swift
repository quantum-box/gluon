import Foundation

/// What the editor holds. Turns into only the changes that were made.
public struct Draft: Equatable, Sendable {
    public struct Field: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public var name: String
        public var hidden: Bool
        /// Position in the saved item, or nil for a new one.
        public let saved: Int?
        /// For a saved field, empty until a new value is typed.
        public var value = ""
        /// One that the kind has a place for. Its name stays, and as long as nothing is typed there is none.
        public private(set) var part: Kind.Part?

        public init(name: String = "", hidden: Bool = true, saved: Int? = nil) {
            (self.name, self.hidden, self.saved) = (name, hidden, saved)
        }
        init(_ part: Kind.Part, saved: Int? = nil) { (name, hidden, self.saved, self.part) = (part.name, part.hidden, saved, part) }
        /// Under another kind the name has no meaning, so it becomes what the owner read beside it.
        mutating func leave() { if let part { (name, self.part) = (part.label, nil) } }
    }
    public struct Address: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public var site: Site

        public init(_ site: Site = Site(url: "")) { self.site = site }
    }

    public var kind = Kind.login {
        didSet {
            guard kind != oldValue else { return }
            fields.removeAll { $0.part != nil && $0.saved == nil && $0.value.isEmpty }
            for i in fields.indices { fields[i].leave() }
            offerParts()
        }
    }
    public var title = ""
    public var username = ""
    /// For a saved one, empty until a new value is typed: like the extra fields, empty means keep.
    public var secret = ""
    public var oneTimeCode = ""
    public var removesSecret = false
    public var removesCode = false
    /// Also without reading them first.
    public var removesNotes = false
    public var notes = ""
    public var addresses: [Address] = []
    public var fields: [Field] = []
    /// Positions in the saved item.
    public var removedPasskeys: Set<Int> = []

    private let before: Item?
    /// Nil while saved notes have not been read. They then stay as they are.
    private var notesBefore: String?
    public var notesAreHidden: Bool { notesBefore == nil }

    public init() {
        (before, notesBefore) = (nil, "")
    }

    public init(_ item: Item) {
        (before, notesBefore) = (item, item.hasNotes ? nil : "")
        (kind, title, username) = (item.kind, item.title, item.username)
        addresses = item.sites.map(Address.init)
        fields = item.fields.enumerated().map { i, f in
            var field = item.kind.part(named: f.name).map { Field($0, saved: i) } ?? Field(name: f.name, saved: i)
            field.hidden = f.hidden
            return field
        }
        offerParts()
    }

    /// Every part that is missing, each after the one it follows. What is there stays in its order.
    private mutating func offerParts() {
        var at = 0
        for part in kind.parts {
            if let i = fields.lastIndex(where: { $0.part?.name == part.name }) { at = max(at, i + 1) } else if part.offered {
                fields.insert(Field(part), at: at)
                at += 1
            }
        }
    }
    /// The place for a part stays, but what was in it goes.
    public mutating func remove(_ field: Field.ID) {
        guard let i = fields.firstIndex(where: { $0.id == field }) else { return }
        if let part = fields[i].part, part.offered { fields[i] = Field(part) } else { fields.remove(at: i) }
    }

    public mutating func show(notes: String) { (self.notes, notesBefore) = (notes, notes) }

    /// Until the owner types a name, a new item is called like its site.
    public mutating func nameAfterSite(replacing last: String) {
        guard before == nil, title == last, let host = addresses.first.flatMap({ $0.site.link?.host() }) else { return }
        title = host
    }

    public var isComplete: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Allowed, as some sites ask for a password alone, but easily missed: only the password would be filled in.
    public var lacksUsername: Bool { kind == .login && username.isBlank && !removesSecret && (!secret.isEmpty || before?.hasSecret == true) }

    public var patch: Patch {
        var p = Patch()
        if title != before?.title { p.title = title }
        if username != before?.username ?? "" { p.username = username }
        if removesSecret { p.secret = "" } else if !secret.isEmpty { p.secret = secret }
        let code = oneTimeCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if removesCode { p.oneTimeCode = "" } else if !code.isEmpty { p.oneTimeCode = code }
        if removesNotes { p.notes = "" } else if let notesBefore, notes != notesBefore { p.notes = notes }
        let sites = addresses.map { Site(url: $0.site.url.trimmingCharacters(in: .whitespaces), wholeSite: $0.site.wholeSite) }.filter { !$0.url.isEmpty }
        if sites != before?.sites ?? [] { p.sites = sites }
        let wanted = fields.filter { $0.saved != nil || $0.part == nil && !$0.name.isEmpty || !$0.value.isEmpty }.map { f in
            Patch.Field(name: f.name, hidden: f.hidden, content: f.saved.flatMap { f.value.isEmpty ? .kept($0) : nil } ?? .new(f.value))
        }
        let unchanged = (before?.fields ?? []).enumerated().map { Patch.Field(name: $1.name, hidden: $1.hidden, content: .kept($0)) }
        if wanted != unchanged { p.fields = wanted }
        p.removedPasskeys = removedPasskeys.sorted()
        return p
    }
}

/// For a site. The usual 20 characters are about 118 bits. No letters that look alike.
public func randomPassword(length: Int = 20, symbols: Bool = true) -> String {
    let plain = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"), marks = Array("-_.!")
    let all = symbols ? plain + marks : plain
    var rng = SystemRandomNumberGenerator()
    while true {
        let s = String((0..<max(length, 12)).map { _ in all.randomElement(using: &rng)! })
        // What sites ask for. Trying again keeps every other password equally likely.
        let has = [s.contains(where: \.isUppercase), s.contains(where: \.isLowercase), s.contains(where: \.isNumber), !symbols || s.contains { marks.contains($0) }]
        if has.allSatisfy(\.self) { return s }
    }
}
