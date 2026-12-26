import Foundation
import GluonCore

/// Files the owner chose arrive open. SQLite needs a path, so an encrypted backup passes through a
/// private folder. A file from 1Password is not encrypted and is read where it is.
struct Exchange: Sendable {
    let folder: URL

    /// Also clears what a crash left.
    init(in parent: URL) {
        folder = parent.appending(path: "exchange", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
    }

    func with<T>(copyOf file: FileHandle?, _ work: (Value) throws -> T) throws -> T {
        let file = try Self.plain(file)
        return try temporary { path in
            guard FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let copy = FileHandle(forWritingAtPath: path) else { throw Failure.storage }
            try Self.copy(file, to: copy)
            return try work(.text(path))
        }
    }

    /// `work` makes a file, which then becomes the content of the owner's new one.
    func with<T>(new file: FileHandle?, _ work: (Value) throws -> T) throws -> T {
        let file = try Self.plain(file)
        return try temporary { path in
            let result = try work(.text(path))
            guard let made = FileHandle(forReadingAtPath: path) else { throw Failure.storage }
            try Self.copy(made, to: file)
            guard fcntl(file.fileDescriptor, F_FULLFSYNC) == 0 || fsync(file.fileDescriptor) == 0 else { throw Failure.storage }
            try Self.compare(made, file)
            return result
        }
    }

    static func inPlace<T>(_ file: FileHandle?, _ work: (Value) throws -> T) throws -> T {
        let file = try plain(file)
        try storage { try file.seek(toOffset: 0) }
        return try withExtendedLifetime(file) { try work(.text("/dev/fd/\(file.fileDescriptor)")) }
    }

    private func temporary<T>(_ work: (String) throws -> T) throws -> T {
        try Self.storage { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        let file = folder.appending(path: UUID().uuidString, directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: file) }
        return try work(file.path(percentEncoded: false))
    }

    /// Not a folder, a pipe or a device, which could block or never end.
    private static func plain(_ file: FileHandle?) throws -> FileHandle {
        var s = stat()
        guard let file else { throw BadMessage() }
        guard fstat(file.fileDescriptor, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw Failure.storage }
        return file
    }

    private static let piece = 1 << 20

    private static func copy(_ from: FileHandle, to: FileHandle) throws {
        try storage {
            var left = Int(try from.seekToEnd()) // a file that keeps growing must not keep us here
            try from.seek(toOffset: 0)
            while left > 0, let b = try from.read(upToCount: min(piece, left)), !b.isEmpty {
                try to.write(contentsOf: b)
                left -= b.count
            }
        }
    }

    private static func compare(_ a: FileHandle, _ b: FileHandle) throws {
        try storage {
            for f in [a, b] { try f.seek(toOffset: 0) }
            while true {
                let (x, y) = (try a.read(upToCount: piece) ?? Data(), try b.read(upToCount: piece) ?? Data())
                guard x == y else { throw Failure.storage }
                if x.isEmpty { return }
            }
        }
    }

    private static func storage<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch { throw Failure.storage }
    }
}
