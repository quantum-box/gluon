import Foundation
import GluonCore

/// What a site says that its passwords must be like, in Apple's own form:
/// https://developer.apple.com/password-rules/, such as `minlength: 8; required: lower; required: digit; allowed: [-_];`.
/// What cannot be understood is left out: the site says so itself if a password does not suit it.
struct PasswordRules {
    private static let usual = 20, longest = 128
    private static let upper = signs(65...90), lower = signs(97...122), digit = signs(48...57)
    private static let special = Set("-~!@#$%^&*_+=`|(){}[:;\"'<>,.?] ")
    /// Left out where there are others: they look alike, or are easily lost in typing and copying.
    private static let confusing = Set("lIO01 `\"'"), calm = Set("-_.!")

    private static func signs(_ codes: ClosedRange<UInt8>) -> Set<Character> { Set(codes.map { Character(UnicodeScalar($0)) }) }

    private var least = 0, most = longest, inARow = Int.max
    /// At least one of each.
    private var required: [Set<Character>] = []
    private var allowed: Set<Character> = []

    init(_ text: String) {
        for rule in Self.split(text, at: ";") {
            guard let colon = rule.firstIndex(of: ":") else { continue }
            let (name, value) = (rule[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), rule[rule.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines))
            switch name {
            case "minlength": least = max(least, Int(value) ?? 0)
            case "maxlength": most = min(most, max(Int(value) ?? most, 1))
            case "max-consecutive": inARow = min(inARow, max(Int(value) ?? inARow, 1))
            case "required": if let s = Self.characters(value) { required.append(s) }
            case "allowed": allowed.formUnion(Self.characters(value) ?? [])
            default: break
            }
        }
        least = min(least, most)
    }

    func allows(_ password: String) -> Bool {
        (least...most).contains(password.count) && required.allSatisfy { !$0.isDisjoint(with: password) }
            && (isOpen || password.allSatisfy(all.contains)) && Self.longestRun(password) <= inARow
    }
    func password() -> String { make(required, all) }
    /// Nil if the site wants something else as well.
    func password(symbols: Bool) -> String? {
        if symbols { return password() }
        let plain = Self.upper.union(Self.lower).union(Self.digit)
        let (parts, rest) = (required.map { $0.intersection(plain) }, all.intersection(plain))
        return parts.contains(where: \.isEmpty) || rest.count < 10 ? nil : make(parts, rest)
    }

    /// The site names no characters, so the usual ones will do.
    private var isOpen: Bool { required.isEmpty && allowed.isEmpty }
    private var all: Set<Character> { isOpen ? Self.upper.union(Self.lower).union(Self.digit).union(Self.calm) : required.reduce(allowed) { $0.union($1) } }

    private func make(_ required: [Set<Character>], _ all: Set<Character>) -> String {
        let length = min(max(Self.usual, least), most)
        let from = Self.clear(all)
        // What most sites ask for, whether they say so or not.
        let usual = [Self.upper, Self.lower, Self.digit].map { $0.intersection(from) }.filter { !$0.isEmpty }
        var rng = SystemRandomNumberGenerator()
        // Rules that leave next to no choice would take for ever. The site then says what it does not like.
        for tries in 1... {
            var s = (required.map(Self.clear) + usual).prefix(length).compactMap { $0.randomElement(using: &rng) }
            while s.count < length, let c = from.randomElement(using: &rng) { s.append(c) }
            s.shuffle(using: &rng)
            if tries == 1000 || Self.longestRun(String(s)) <= inARow { return String(s) }
        }
        return ""
    }

    private static func clear(_ s: Set<Character>) -> Set<Character> {
        let marks = s.intersection(special), calm = s.intersection(calm)
        let better = s.subtracting(confusing).subtracting(calm.isEmpty ? [] : marks.subtracting(calm))
        return better.isEmpty ? s : better
    }
    private static func longestRun(_ s: String) -> Int {
        var (longest, now, last) = (0, 0, Character?.none)
        for c in s {
            now = c == last ? now + 1 : 1
            (last, longest) = (c, max(longest, now))
        }
        return longest
    }
    /// Such as `upper, [-_]`. Nil if nothing of it is known.
    private static func characters(_ text: String) -> Set<Character>? {
        var all = Set<Character>()
        for one in split(text, at: ",").map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            switch one.lowercased() {
            case "upper": all.formUnion(upper)
            case "lower": all.formUnion(lower)
            case "digit": all.formUnion(digit)
            case "special": all.formUnion(special)
            case "ascii-printable", "unicode": all.formUnion(upper.union(lower).union(digit).union(special))
            default: if one.count > 2, one.first == "[", one.last == "]" { all.formUnion(one.dropFirst().dropLast().filter { $0.isASCII && !$0.isNewline }) }
            }
        }
        return all.isEmpty ? nil : all
    }
    /// Not inside of `[…]`, which may hold the same sign.
    private static func split(_ text: String, at sign: Character) -> [String] {
        var (all, inside) = ([""], false)
        let text = Array(text)
        for (i, c) in text.enumerated() {
            if c == "[", !inside { inside = true } else if c == "]", inside {
                // One that is meant itself stands last: `[abc]]`.
                inside = i + 1 < text.count && text[i + 1] == "]"
            }
            if c == sign, !inside { all.append("") } else { all[all.count - 1].append(c) }
        }
        return all
    }
}
