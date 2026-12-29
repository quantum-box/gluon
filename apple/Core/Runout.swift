import Foundation
import Security

/// Until when macOS starts these programs. A development signature is good for as long as the profile that was
/// packed into the app with it, and nobody is told when that ends: the app just does not open any more.
public struct Runout: Equatable, Sendable {
    public let day: Date
    public init(_ day: Date) { self.day = day }

    /// The earliest of all profiles in the app: without its agent the window is of no use. Nil for a build
    /// that has none, or if none can be read.
    public init?(of app: URL) {
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)
        let days = files?.compactMap { ($0 as? URL).flatMap { $0.lastPathComponent == "embedded.provisionprofile" ? Self.day(in: $0) : nil } }
        guard let first = days?.min() else { return nil }
        self.init(first)
    }

    private static func day(in file: URL) -> Date? {
        var decoder: CMSDecoder?, content: CFData?
        // Who signed it is no question here: the file is sealed by the signature of the app.
        guard let data = try? Data(contentsOf: file), CMSDecoderCreate(&decoder) == errSecSuccess, let decoder,
              data.withUnsafeBytes({ $0.baseAddress.map { p in CMSDecoderUpdateMessage(decoder, p, data.count) } }) == errSecSuccess,
              CMSDecoderFinalizeMessage(decoder) == errSecSuccess, CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content,
              let list = try? PropertyListSerialization.propertyList(from: content as Data, format: nil) as? [String: Any]
        else { return nil }
        return list["ExpirationDate"] as? Date
    }

    public static let warnsFor: TimeInterval = 30 * 86400
    public func isNear(_ now: Date = .now) -> Bool { day.timeIntervalSince(now) <= Self.warnsFor }
    /// Programs that run already go on until they end.
    public func isOver(_ now: Date = .now) -> Bool { day <= now }
}
