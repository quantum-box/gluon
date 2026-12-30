import CryptoKit
import Foundation

/// The recovery code as a file of the owner. It opens the vault, so whoever writes it leaves nothing else behind.
struct CodeFile: Codable, Equatable, Sendable {
    let place: URL
    /// Of what is written, so that only our own file is ever thrown away. Says nothing about the code.
    private let digest: Data

    init(_ page: Data, at place: URL) { (self.place, digest) = (place, Data(SHA256.hash(data: page))) }

    /// Writes `page` under a name that nothing has yet, and returns the code as it is found in the file again.
    func write(_ page: Data, with code: String, read: (Data) -> String?) throws -> String {
        guard !FileManager.default.fileExists(atPath: place.path(percentEncoded: false)) else { throw Failure.alreadyExists }
        // Under the owner's name there is a whole page or none.
        var partial = place.appendingPathExtension("\(UUID().uuidString.prefix(8)).partial")
        let new = try FileHandle.new(at: partial) // for the owner alone
        let path = partial.path(percentEncoded: false)
        do {
            defer { try? new.close() }
            try new.write(contentsOf: page)
            try new.synchronize()
            // Time Machine would keep a copy that nobody thinks of. Not every drive can note that.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? partial.setResourceValues(values)
        } catch {
            unlink(path)
            throw Failure.storage
        }
        do { try GluonCore.place(partial, at: place) } catch {
            unlink(path)
            throw error
        }
        // By its name, as the owner will find it.
        guard let found = try? Data(contentsOf: place), found == page, let kept = read(found), Self.isSame(kept, code) else {
            discard()
            throw Failure.storage
        }
        return kept
    }

    /// For a code that will never open anything.
    func discard() {
        guard let found = try? Data(contentsOf: place), Data(SHA256.hash(data: found)) == digest else { return }
        unlink(place.path(percentEncoded: false))
    }

    /// As the vault compares them: hyphens, spaces and small letters do not count.
    static func isSame(_ a: String, _ b: String) -> Bool {
        func plain(_ s: String) -> String { s.filter { !"- \r\n".contains($0) }.uppercased() }
        return !b.isEmpty && plain(a) == plain(b)
    }
}

/// A new recovery code that has left Gluon although the vault has not taken it. Kept in the settings of the app,
/// because the app may end at any moment and that code would look like the one that counts. Never holds the code.
struct Unfinished: Codable, Equatable, Sendable {
    var file: CodeFile?
    /// It may be on paper, although nobody has said so.
    var onPaper = false
    /// The `Op` that has begun to give it to the vault. From then on it may count.
    var asked: UInt32?

    static func useless(justNow: Bool = true, file: Bool, paper: Bool) -> String {
        let rest = switch (file, paper) {
        case (true, false): L("If you still have the file you saved, delete it, also where you moved it, such as a USB drive.")
        case (true, true): L("If you still have the file you saved or a copy on paper, destroy both.")
        default: L("If you have it on paper, throw it away.")
        }
        return sentences(justNow ? L("The recovery code from a moment ago does not work.") : L("The recovery code from that time does not work."), rest)
    }
}
