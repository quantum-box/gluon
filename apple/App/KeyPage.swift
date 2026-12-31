import AppKit
import GluonCore
import PDFKit

/// The one page that holds a Secret Key, as `RecoveryPage` holds a recovery code. A phone can read it with its camera.
/// Never holds the master password.
enum KeyPage {
    static var title: String { L("Gluon Secret Key") }

    static func make(_ code: String, _ now: Date = .now) -> Data? {
        let (body, bold) = (NSFont.systemFont(ofSize: 11.5), NSFont.systemFont(ofSize: 12, weight: .semibold))
        let all = NSMutableAttributedString()
        func add(_ s: String, _ font: NSFont, before: CGFloat = 0) { all.append(RecoveryPage.line(s, font, before: before)) }
        add(title, .systemFont(ofSize: 24, weight: .semibold))
        add(L("With this key and your master password, Gluon starts on a new device, even if you have lost all the others. The master password is not written here."), body, before: 8)
        add(RecoveryPage.lines(of: code), .monospacedSystemFont(ofSize: 17, weight: .medium), before: 26)
        add(L("Made on: \(RecoveryPage.day(now))"), body, before: 14)
        add(L("How to use it"), bold, before: 26)
        add(L("1. Install Gluon on the new device, and choose to start with the Secret Key."), body, before: 4)
        add(L("2. Scan the QR code below, or type the key above."), body)
        add(L("3. Enter the master password that you had when you made this key."), body)
        add(L("Keep it safe"), bold, before: 26)
        add(L("Anyone who has both this and your master password can read everything, from anywhere. Print it or move it to a USB drive, and keep it in a place that you can lock. After that, delete this file from your Mac."), body, before: 4)
        add(L("If you make a new Secret Key, this one no longer works."), body, before: 4)
        return RecoveryPage.draw(title, all, PairSheet.picture(code))
    }

    static func code(in page: Data) -> String? { RecoveryPage.code(in: page, "GSK0", 32) }
}
