import AppKit
import GluonCore
import PDFKit

/// The one page that holds a recovery code: made on this Mac, and read again on this Mac. Never holds the
/// master password.
enum RecoveryPage {
    static var title: String { L("Gluon Recovery Code") }
    /// After the first one, "VLT1".
    static func groups(of code: String) -> [String] { code.split(separator: "-").dropFirst().map(String.init) }

    static func make(_ code: String, _ now: Date = .now) -> Data? {
        let out = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 595, height: 842) // A4
        guard let to = CGDataConsumer(data: out),
              let pdf = CGContext(consumer: to, mediaBox: &paper, [kCGPDFContextTitle: title, kCGPDFContextCreator: "Gluon"] as CFDictionary) else { return nil }
        pdf.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: pdf, flipped: false)
        text(code, now).draw(with: paper.insetBy(dx: 56, dy: 56), options: .usesLineFragmentOrigin)
        NSGraphicsContext.restoreGraphicsState()
        pdf.endPDFPage()
        pdf.closePDF()
        return out as Data
    }

    /// The code in a page like that, however far it has travelled. Nil if there is none, or more than one.
    static func code(in page: Data) -> String? {
        guard let text = PDFDocument(data: page)?.string else { return nil }
        let plain = String(text.filter { !$0.isWhitespace && $0 != "-" })
        let all = plain.matches(of: /VLT1[0-9A-Z]{58}/)
        guard let found = all.first, all.count == 1 else { return nil }
        let rest = Array(found.output.dropFirst(4))
        return (["VLT1"] + stride(from: 0, to: rest.count, by: 5).map { String(rest[$0..<min($0 + 5, rest.count)]) }).joined(separator: "-")
    }

    /// Of a file that the owner chose. Ours has some 50 kB, and nothing else is worth the wait.
    static func code(from file: URL) async -> String? {
        await Task.detached {
            guard let open = try? FileHandle(forReadingFrom: file), let page = try? open.read(upToCount: 4 << 20) else { return nil }
            return code(in: page)
        }.value
    }

    private static func text(_ code: String, _ now: Date) -> NSAttributedString {
        let all = NSMutableAttributedString()
        func add(_ s: String, _ font: NSFont, before: CGFloat = 0, indent: CGFloat = 0) {
            let p = NSMutableParagraphStyle()
            (p.paragraphSpacingBefore, p.lineSpacing, p.headIndent) = (before, 5, indent)
            all.append(NSAttributedString(string: s + "\n", attributes: [.font: font, .foregroundColor: NSColor.black, .paragraphStyle: p]))
        }
        let (body, bold) = (NSFont.systemFont(ofSize: 11.5), NSFont.systemFont(ofSize: 12, weight: .semibold))
        add(title, .systemFont(ofSize: 24, weight: .semibold))
        add(L("This code opens your Gluon vault if you forget your master password. The master password is not written here."), body, before: 8)
        let parts = code.split(separator: "-")
        let lines = stride(from: 0, to: parts.count, by: 5).map { parts[$0..<min($0 + 5, parts.count)].joined(separator: "-") }
        add(lines.joined(separator: "-\u{2028}"), .monospacedSystemFont(ofSize: 17, weight: .medium), before: 26)
        add(L("Made on: \(day(now))"), body, before: 14)
        add(L("How to use it"), bold, before: 26)
        add(L("1. On Gluon’s lock screen, choose “Open with Recovery Code”."), body, before: 4)
        add(L("2. Choose this file with “Read from a File…”, or type the code above."), body)
        add(L("3. Once the vault is open, choose a new master password."), body)
        add(L("Keep it safe"), bold, before: 26)
        add(L("Anyone who has both this and the vault or a backup can open everything. Print it or move it to a USB drive, and keep it in a place that you can lock. After that, delete this file from your Mac."), body, before: 4)
        add(L("If you make a new recovery code, this one no longer works with your current vault."), body, before: 4)
        return all
    }
    /// 2026年12月30日, or December 30, 2026.
    private static func day(_ d: Date) -> String {
        d.formatted(Date.FormatStyle(date: .long, time: .omitted, locale: Texts.now.locale, calendar: .init(identifier: .gregorian)))
    }

    /// Returns whether the owner let it be printed. What the printer does then is out of our sight.
    @MainActor static func print(_ code: String) async -> Bool {
        guard let page = make(code), let window = NSApplication.shared.keyWindow,
              let job = PDFDocument(data: page)?.printOperation(for: .shared, scalingMode: .pageScaleDownToFit, autoRotate: false) else { return false }
        job.jobTitle = "Gluon" // anybody at the printer can read it
        return await withCheckedContinuation { done in
            let told = Told { done.resume(returning: $0) }
            job.runModal(for: window, delegate: told, didRun: #selector(Told.ended(_:_:_:)), contextInfo: Unmanaged.passRetained(told).toOpaque())
        }
    }
    private final class Told: NSObject {
        let act: (Bool) -> Void
        init(_ act: @escaping (Bool) -> Void) { self.act = act }
        @objc func ended(_ job: NSPrintOperation, _ printed: Bool, _ me: UnsafeMutableRawPointer) {
            Unmanaged<Told>.fromOpaque(me).release()
            act(printed)
        }
    }
}

/// So that no two files made on one day get the same name.
func fileTime(_ d: Date = .now) -> String {
    d.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
}
