import Foundation

/// How the backups go that the agent makes on its own.
public struct Backups: Equatable, Sendable {
    /// Days with a backup, from the latest back.
    public static let days = 30

    public var folder: String
    /// The owner has chosen no other.
    public var isUsual: Bool
    /// When one was last written, or found to hold all there is, and read back.
    public var last: Date?
    public var items: Int
    /// Why the latest attempt failed.
    public var failure: Failure?
    /// The vault has been open for a while, and there is still none from the last week.
    public var isLate: Bool

    /// Folders in which backups from before a replacement of the keys may still be. They open with the old password.
    public var old: [String]

    public init(folder: String, isUsual: Bool, last: Date?, items: Int, failure: Failure? = nil, isLate: Bool = false, old: [String] = []) {
        (self.folder, self.isUsual, self.last, self.items, self.failure, self.isLate, self.old) = (folder, isUsual, last, items, failure, isLate, old)
    }

    public var needsAttention: Bool { failure != nil || isLate }

    public var problem: String? {
        switch failure {
        case nil: isLate ? L("No backup could be made for a while") : nil
        case .notFound: L("The backup folder was not found. If it is on an external disk, connect the disk")
        case .integrityFailure: L("No backup can be made, because the vault has an item that cannot be read. Backups work again after you delete that item. If you cannot find it, restore an earlier backup")
        default: L("The backup folder could not be written to. Check that there is free space and that the disk is connected. If that does not help, choose another folder")
        }
    }

    package var value: [Value] {
        [.text(folder), .flag(isUsual), .maybe(last.map { .number(UInt64(max(0, $0.timeIntervalSince1970))) }), .number(UInt64(items)),
         .number(UInt64(failure?.rawValue ?? 0)), .flag(isLate), .list(old.map(Value.text))]
    }
    package init(_ p: inout Parts) throws {
        (folder, isUsual) = (try p.text(), try p.flag())
        var time = try Parts(try p.next())
        last = time.isEmpty ? nil : Date(timeIntervalSince1970: Double(try time.number()))
        items = try p.count()
        let code = Int32(clamping: try p.number())
        (failure, isLate) = (code == 0 ? nil : Failure(rawValue: code) ?? .storage, try p.flag())
        old = try p.texts()
    }
}
