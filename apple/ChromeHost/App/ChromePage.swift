import Foundation
import Observation

/// What the settings say about Chrome, and the two things the owner can do there.
@MainActor @Observable
final class ChromePage {
    enum State { case none, ours, other }

    private(set) var state = State.none
    private(set) var problem: String?
    private let setup: ChromeSetup
    var file: String { (setup.file.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath }
    var contents: String { setup.contents }
    var extensionFolder: URL { setup.extensionFolder }
    /// Chrome's own page. Nobody but the owner can open it: Chrome ignores links to it.
    static let address = "chrome://extensions"

    init(_ setup: ChromeSetup) { self.setup = setup }

    /// Writes nothing.
    func look() { state = setup.isInstalled ? .ours : setup.present == nil ? .none : .other }

    func install() {
        attempt("登録できませんでした。ファイルは変わっていません") { try setup.install() }
    }
    /// Takes away the one file, and nothing else in Chrome's folder.
    func remove() {
        attempt("登録を消せませんでした。Finderで上のファイルを消してください") { try setup.remove() }
    }

    private func attempt(_ failed: String, _ work: () throws -> Void) {
        problem = nil
        do { try work() } catch ChromeSetup.Trouble.noChrome {
            problem = "このMacにChromeの設定がありません。Chromeを一度開いてから、もう一度押してください"
        } catch ChromeSetup.Trouble.noHost {
            problem = "Gluonの中に、Chromeとつなぐ部分がありません。Gluonを入れ直してください"
        } catch { problem = failed }
        look()
    }
}
