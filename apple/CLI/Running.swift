import Foundation
import GluonCore

/// `vlt run`: starts a command whose environment holds the secrets themselves where there were references.
enum Running {
    typealias Variable = (name: String, value: String)
    typealias Start = @Sendable (_ command: [String], _ environment: [[UInt8]]) -> Int32
    struct BadLine: Error, Equatable { let number: Int }
    /// Nothing is started unless every variable has its secret.
    struct Withheld: Error { let name: String, why: any Error }

    /// `NAME=value` in bytes, as this program was given them. What we do not change must arrive unchanged.
    static var current: [[UInt8]] {
        var (all, next) = ([[UInt8]](), environ)
        while let entry = next.pointee {
            all.append(Array(UnsafeBufferPointer(start: entry, count: strlen(entry))).map(UInt8.init(bitPattern:)))
            next += 1
        }
        return all
    }

    /// The lines of an env file. Whatever other programs would read in different ways is refused, not guessed.
    static func variables(in text: String) throws -> [Variable] {
        var all = [Variable]()
        for (n, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            var rest = line.drop(while: \.isWhitespace)
            if rest.isEmpty || rest.hasPrefix("#") { continue }
            if rest.hasPrefix("export ") { rest = rest.dropFirst(7).drop(while: \.isWhitespace) }
            guard let equals = rest.firstIndex(of: "="), let value = content(of: rest[rest.index(after: equals)...]) else { throw BadLine(number: n + 1) }
            let name = String(rest[..<equals])
            guard name.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil, !value.utf8.contains(0) else { throw BadLine(number: n + 1) }
            all.append((name, value))
        }
        return all
    }

    private static func content(of raw: Substring) -> String? {
        let start = raw.drop(while: \.isWhitespace)
        guard let quote = start.first, quote == "'" || quote == "\"" else {
            // A comment has a space before it, so `a#b` is one value.
            let end = raw.indices.first { raw[$0] == "#" && $0 > raw.startIndex && raw[raw.index(before: $0)].isWhitespace }
            return raw[..<(end ?? raw.endIndex)].trimmingCharacters(in: .whitespaces)
        }
        let inside = start.dropFirst()
        guard let close = inside.firstIndex(of: quote) else { return nil }
        let (value, after) = (inside[..<close], inside[inside.index(after: close)...])
        let more = after.drop(while: \.isWhitespace)
        guard more.isEmpty || (more.hasPrefix("#") && after.first?.isWhitespace == true), quote == "'" || !value.contains("\\") else { return nil }
        return String(value)
    }

    /// The files win over what was there, and a later line over an earlier one. Each reference is asked for once.
    static func environment(_ base: [[UInt8]], _ added: [Variable], read: (String) throws -> String) throws -> [[UInt8]] {
        let new = Dictionary(added.map { ($0.name, $0.value) }) { $1 }
        var entries = base.filter { entry in new[String(decoding: entry.prefix { $0 != UInt8(ascii: "=") }, as: UTF8.self)] == nil }
        entries += new.sorted { $0.key < $1.key }.map { Array("\($0.key)=\($0.value)".utf8) }
        var known = [String: String]()
        return try entries.map { entry in
            guard let equals = entry.firstIndex(of: UInt8(ascii: "=")), entry[(equals + 1)...].starts(with: "op://".utf8) else { return entry }
            let (name, reference) = (String(decoding: entry[..<equals], as: UTF8.self), String(decoding: entry[(equals + 1)...], as: UTF8.self))
            do {
                let secret = try known[reference] ?? read(reference)
                // An environment ends each value there, so the command would get only a part.
                guard !secret.utf8.contains(0) else { throw Failure.notGiven }
                known[reference] = secret
                return Array(entry[...equals]) + Array(secret.utf8)
            } catch { throw Withheld(name: name, why: error) }
        }
    }

    /// Turns this program into the command, so Ctrl-C, the terminal and the exit status are the command's own.
    /// Returns only if that failed, or if not `replacing`, as in the tests.
    static func start(_ command: [String], _ environment: [[UInt8]], replacing: Bool = true) -> Int32 {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var signals = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGPIPE) // ignored here, but the command must not start that way
        posix_spawnattr_setsigdefault(&attributes, &signals)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | (replacing ? POSIX_SPAWN_SETEXEC : 0)))
        let words = command.map { strdup($0) } + [nil]
        let variables = environment.map { entry in (entry + [0]).withUnsafeBufferPointer { b in b.withMemoryRebound(to: CChar.self) { strdup($0.baseAddress!) } } } + [nil]
        defer { (words + variables).forEach { free($0) } }
        var process = pid_t()
        let failed = posix_spawnp(&process, command[0], nil, &attributes, words, variables)
        guard failed == 0 else { return failed == ENOENT ? 127 : 126 } // as shells do
        var status: Int32 = 0
        while waitpid(process, &status, 0) == -1, errno == EINTR {}
        return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + status & 0x7f
    }
}
