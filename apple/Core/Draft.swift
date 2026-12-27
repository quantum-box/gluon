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

        public init(name: String = "", hidden: Bool = true, saved: Int? = nil) {
            (self.name, self.hidden, self.saved) = (name, hidden, saved)
        }
    }
    public struct Address: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public var site: Site

        public init(_ site: Site = Site(url: "")) { self.site = site }
    }

    public var kind = Kind.login
    public var title = ""
    public var username = ""
    /// For a saved one, empty until a new value is typed: like the extra fields, empty means keep.
    public var secret = ""
    public var oneTimeCode = ""
    public var removesSecret = false
    public var removesCode = false
    public var notes = ""
    public var addresses: [Address] = []
    public var fields: [Field] = []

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
        fields = item.fields.enumerated().map { Field(name: $1.name, hidden: $1.hidden, saved: $0) }
    }

    public mutating func show(notes: String) { (self.notes, notesBefore) = (notes, notes) }

    public var isComplete: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty }

    public var patch: Patch {
        var p = Patch()
        if title != before?.title { p.title = title }
        if username != before?.username ?? "" { p.username = username }
        if removesSecret { p.secret = "" } else if !secret.isEmpty { p.secret = secret }
        let code = oneTimeCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if removesCode { p.oneTimeCode = "" } else if !code.isEmpty { p.oneTimeCode = code }
        if let notesBefore, notes != notesBefore { p.notes = notes }
        let sites = addresses.map { Site(url: $0.site.url.trimmingCharacters(in: .whitespaces), wholeSite: $0.site.wholeSite) }.filter { !$0.url.isEmpty }
        if sites != before?.sites ?? [] { p.sites = sites }
        let wanted = fields.filter { $0.saved != nil || !$0.name.isEmpty || !$0.value.isEmpty }.map { f in
            Patch.Field(name: f.name, hidden: f.hidden, content: f.saved.flatMap { f.value.isEmpty ? .kept($0) : nil } ?? .new(f.value))
        }
        let unchanged = (before?.fields ?? []).enumerated().map { Patch.Field(name: $1.name, hidden: $1.hidden, content: .kept($0)) }
        if wanted != unchanged { p.fields = wanted }
        return p
    }
}

/// For a site: 20 random characters, about 118 bits.
public func randomPassword() -> String {
    let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789-_.!")
    var rng = SystemRandomNumberGenerator()
    return String((0..<20).map { _ in letters.randomElement(using: &rng)! })
}
