/// Which of the two Gluons this program was built as. "Dev" is for trying things out on the owner's own Mac, the
/// other one is for other people. Fixed when it is built, so nothing on the Mac can change it. The same values are in
/// edition.sh and project.yml, and check.sh compares them with what is in the finished programs.
package enum Edition {
    #if GLUON_RELEASE
    /// Every program, service, folder and note in the keychain is named after it.
    package static let id = "com.quantum-box.gluon"
    package static let name = "Gluon"
    /// In the owner's home, for git.
    package static let folder = ".gluon"
    /// Chrome allows no hyphen.
    package static let chrome = "com.quantum_box.gluon"
    /// Only what Apple has looked through, so that no build made for testing is ever let in.
    package static let needsDeveloperID = true
    #else
    package static let id = "com.quantum-box.gluon-dev"
    package static let name = "Gluon Dev"
    package static let folder = ".gluon-dev"
    package static let chrome = "com.quantum_box.gluon_dev"
    package static let needsDeveloperID = false
    #endif
    /// The only Chrome extension that may ask. Its ID follows from the key in its manifest. The store gives the
    /// released one another ID, and then each edition gets its own here; see chrome/store.md.
    package static let chromeExtension = "chrome-extension://pncglncehonaijjdkgdmelnngjejmcgk/"
}
