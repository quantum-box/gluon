import Foundation
import GluonCore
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
        attempt(L("It could not be registered. The file has not changed")) { try setup.install() }
    }
    /// Takes away the one file, and nothing else in Chrome's folder.
    func remove() {
        attempt(L("The registration could not be removed. Please delete the file above in Finder")) { try setup.remove() }
    }

    private func attempt(_ failed: String, _ work: () throws -> Void) {
        problem = nil
        do { try work() } catch ChromeSetup.Trouble.noChrome {
            problem = L("This Mac has no Chrome settings. Open Chrome once, and then press the button again")
        } catch ChromeSetup.Trouble.noHost {
            problem = L("The part of Gluon that connects to Chrome is missing. Please install Gluon again")
        } catch { problem = failed }
        look()
    }
}
