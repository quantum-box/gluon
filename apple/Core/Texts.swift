import Foundation
#if canImport(MachO)
import MachO
#endif

/// A text of ours in the owner's language. In the code it is in English, which is also what Texts.xcstrings
/// finds the other languages by.
public func L(_ p: Phrase) -> String { Texts.now.say(p) }

/// What `L` takes. `"\(n) items"` is looked up as `%@ items`, so that another language can put things in another order.
public struct Phrase: ExpressibleByStringInterpolation, Sendable {
    let key: String
    let parts: [String]
    /// The first number in it. It decides between one and many.
    let count: Int?

    public init(stringLiteral s: String) { (key, parts, count) = (s.replacing("%", with: "%%"), [], nil) }
    public init(stringInterpolation i: StringInterpolation) { (key, parts, count) = (i.key, i.parts, i.count) }

    public struct StringInterpolation: StringInterpolationProtocol, Sendable {
        var key = "", parts = [String](), count: Int?
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ s: String) { key += s.replacing("%", with: "%%") }
        public mutating func appendInterpolation(_ s: some StringProtocol) {
            key += "%@"
            parts.append(String(s))
        }
        public mutating func appendInterpolation(_ n: some BinaryInteger) {
            count = count ?? Int(clamping: n)
            appendInterpolation(String(n))
        }
    }
}

/// All texts, as part of the program itself: a file beside it could be changed without breaking the signature
/// of the running program, and then a question of the agent would say something else than what it asks. `vlt`
/// has no place for files anyway. Each program is linked with Texts.xcstrings, see project.yml.
package struct Texts: Sendable {
    /// English first: it is for everybody whose language is missing.
    package static let languages = ["en", "ja"]
    package static let mine = Texts(Bundle.preferredLocalizations(from: languages, forPreferences: Locale.preferredLanguages).first ?? "en")
    /// For a test that wants another language than that of this Mac.
    @TaskLocal package static var other: Texts?

    package let language: String
    package var locale: Locale { Locale(identifier: language) }
    private let all: [String: File.Text]

    package init(_ language: String) { self.init(language, Self.linked) }
    package init(_ language: String, _ file: Data) {
        self.language = language
        let strings = (try? JSONDecoder().decode(File.self, from: file))?.strings ?? [:]
        all = strings.compactMapValues { $0.localizations?[language] }
    }
    package static var now: Texts { other ?? mine }
    package var isEmpty: Bool { all.isEmpty }
    /// How the code writes what is said here as `text`.
    package func keys(of text: String) -> [String] { all.filter { $0.value.stringUnit?.value == text }.map(\.key) }

    func say(_ p: Phrase) -> String {
        let text = all[p.key]
        let plural = text?.variations?.plural
        return Self.fill((p.count == 1 ? plural?["one"] : nil)?.stringUnit?.value ?? plural?["other"]?.stringUnit?.value ?? text?.stringUnit?.value ?? p.key, p.parts)
    }

    /// Only once, so nothing in a name is ever taken for a place to fill.
    static func fill(_ text: String, _ parts: [String]) -> String {
        var out = "", next = 0, rest = Substring(text)
        while let at = rest.firstIndex(of: "%") {
            out += rest[..<at]
            rest = rest[rest.index(after: at)...]
            if rest.first == "%" {
                out += "%"
                rest.removeFirst()
                continue
            }
            var place = next
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            if let n = Int(digits), rest.dropFirst(digits.count).hasPrefix("$@") {
                place = n - 1
                rest = rest.dropFirst(digits.count + 2)
            } else {
                next += 1
                rest = rest.dropFirst() // the @
            }
            if parts.indices.contains(place) { out += parts[place] }
        }
        return out + rest
    }

    /// What of Apple's format for such files is used here.
    fileprivate struct File: Decodable {
        struct Unit: Decodable { let value: String }
        struct Form: Decodable { let stringUnit: Unit? }
        struct Variations: Decodable { let plural: [String: Form]? }
        struct Text: Decodable, Sendable { let stringUnit: Unit?, variations: Variations? }
        struct One: Decodable { let localizations: [String: Text]? }
        let strings: [String: One]
    }

    private static var linked: Data {
        #if canImport(MachO)
        var size: UInt = 0
        let image = #dsohandle.assumingMemoryBound(to: mach_header_64.self)
        guard let start = getsectiondata(image, "__TEXT", "__texts", &size) else { return Data() }
        return Data(bytes: start, count: Int(size))
        #else
        return Data()
        #endif
    }
}

/// Whole sentences, one after the other. Empty ones are left out.
public func sentences(_ all: String...) -> String { sentences(all) }
public func sentences(_ all: [String]) -> String { all.filter { !$0.isEmpty }.joined(separator: L(" ")) }

/// Between two things in one line that belong together.
public var gap: String { L("  ") }

public extension [String] {
    /// Things of the same kind, one after the other.
    var listed: String { joined(separator: L(", ")) }
}
public extension String {
    /// Closed, so that another sentence can follow.
    var ended: String { hasSuffix("。") || hasSuffix(".") ? self : L("\(self).") }
}
