import Foundation

/// The numbers are defined in vault-service, where a test compares both lists.
package enum Op: UInt32, CaseIterable, Sendable {
    case open = 1
    case close = 2
    case create = 3
    case unlock = 4
    case lock = 5
    case state = 6
    case list = 7
    case reveal = 8
    case oneTimeCode = 9
    case add = 10
    case edit = 11
    case delete = 12
    case prepareRecovery = 13
    case confirmRecovery = 14
    case prepareRotation = 15
    case rotate = 16
    case cancelRotation = 17
    case backup = 18
    case verifyBackup = 19
    case restore = 20
    case previewImport = 21
    case commitImport = 22
    case checkPassword = 23
    case suggestPassword = 24
    case listRescuable = 25
    case examine = 26
    case rescue = 27
    case unlockEnrolling = 28
    case unlockDevice = 29
    case forgetDevice = 30
    case siteOrigin = 31
    case pageOrigin = 32
    case match = 33
    case fill = 34
    case passkeyCheck = 35
    case passkeyMatch = 36
    case passkeySign = 37
    case passkeyPlan = 38
    case passkeyCreate = 39
    case sshAnswer = 40
    case setRule = 41
    case removeRule = 42
    case makeSshKey = 43
    case ruleCheck = 44
    case httpPrepare = 45
    case httpCheck = 46
    case locate = 47
    case keepBackup = 48
    case unlockKeeping = 49
    case unlockKept = 50
    case syncState = 51
    case syncFound = 52
    case syncRequest = 53
    case syncAnswered = 54
    case syncStep = 55
    case syncInvite = 56
    case syncApplicant = 57
    case syncAdmit = 58
    case syncJoin = 59
    case syncJoined = 60
    case syncConfirm = 61
    case syncRemove = 62
    case syncChoices = 63
    case syncChoose = 64
    case syncSettle = 65
    case syncLeave = 66
    case shareState = 67
    case shareGreet = 68
    case shareGreeted = 69
    case shareAnswer = 70
    case shareAnswered = 71
    case shareKeep = 72
    case shareItem = 73
    case shareFollow = 74
    case shareForget = 75
    case shelves = 76
    case arrange = 77
    case review = 78
    case passwordHint = 79
    case passwordFits = 80
    case spareState = 81
    case spareNew = 82
    case spareMake = 83
    case spareShow = 84
    case spareEnter = 85
    case spareRequest = 86
    case spareAnswered = 87
    case duplicate = 88
    case emptyTrash = 89
    case keepMade = 90
    case listMade = 91
    case leakPrefixes = 92
    case leakCount = 93
    case files = 94
    case addFile = 95
    case saveFile = 96
    case removeFile = 97
    case ownPasskeyNew = 98
    case ownPasskeyKeep = 99
    case ownPasskeyWanted = 100
    case unlockOwnPasskey = 101
    case vaults = 102
    case nameVault = 103
    case dropVault = 104
}

public enum Failure: Int32, Error, CaseIterable, Sendable {
    case badRequest = 1
    case weakPassword = 2
    case badOneTimeCode = 3
    case notAnExport = 4
    case notABackup = 5
    case badSite = 6
    case badKey = 7
    case badRule = 8
    case badCredential = 9
    case unlockFailed = 10
    case recoveryNotConfigured = 11
    case codeMistyped = 12
    case unsupportedFormat = 13
    case integrityFailure = 14
    case revisionConflict = 15
    case rollbackRejected = 16
    case anchorMissing = 17
    case anchorPending = 18
    case rotationInterrupted = 19
    case passwordReused = 20
    case notCommitted = 21
    case indeterminate = 22
    case resourceLimit = 23
    case sessionExpired = 24
    case requestIdReused = 25
    case notFound = 26
    case alreadyExists = 27
    case busy = 28
    case randomUnavailable = 29
    case storage = 30
    case checkpointUnavailable = 31
    case trialFormat = 32
    case syncRefused = 33
    case syncConflicting = 34
    case syncNotAllowed = 35

    // From the agent, or from the way to it. The vault does not know these.
    case notConfirmed = 101
    case promptOpen = 102
    case tooManyCancels = 103
    case cannotWatch = 104
    case notAllowed = 105
    case passwordNeeded = 106
    case unreachable = 107
    case impostor = 108
    case outdated = 109
    case unsigned = 110
    case tooManySites = 111
    case openGluon = 112
    case badPage = 113
    case chooseOne = 114
    case passkeyNotPossible = 115
    /// All that a program in the terminal learns when it gets nothing, whatever the reason.
    case notGiven = 116
    case noAnswer = 117
    case answerWithheld = 118
    case badFolder = 119
    case noPhone = 120
    case phoneUnreachable = 121
    case syncUnreachable = 122
    case syncUnknown = 123
    case syncShut = 124
    case syncFull = 125
    case badSyncCode = 126
    case badSecretKey = 127
    case oldSecretKey = 128
    case tooManyTries = 129
    case leaksUnreachable = 130
    case fileTooLarge = 131
    case passkeyUseless = 132
    case passkeyUnavailable = 133

    public var message: String {
        switch self {
        case .badRequest, .requestIdReused, .notAllowed: L("There was an error inside the app. Nothing was changed")
        case .weakPassword: L("The password is too weak. Choose one with at least 12 characters that is hard to guess")
        case .badOneTimeCode: L("The setup of the one-time code cannot be read. Paste the setup key exactly as the site shows it")
        case .notAnExport: L("This cannot be read as a file exported from another app (.1pux or .csv)")
        case .notABackup: L("The file you chose is not a Gluon backup, or it is damaged. Your vault is not affected")
        case .badSite: L("Write the address of the site like “https://example.com”. “Use AutoFill on the whole site” is only possible for a registered domain")
        case .badKey: L("This key cannot make signatures. Only Ed25519 SSH keys without a passphrase work")
        case .badRule: L("This rule cannot be saved. The name needs 1 to 60 characters, and the limit is 1 to 1000 times an hour. The server is a name like “api.example.com”. The path is like “/v1/me”, or like “/v1/*” with “/*” only at the end")
        case .badCredential: L("The secret of this item cannot be sent to a server in the way this rule says. It must be a long random value that nobody can guess (about 16 characters or more), without spaces or line breaks")
        case .unlockFailed: L("The vault could not be opened. The password or the recovery code is wrong, or the vault is damaged")
        case .recoveryNotConfigured: L("No recovery code is registered")
        case .codeMistyped: L("The recovery code has a typing mistake. Nothing was changed")
        case .unsupportedFormat: L("This was made with a newer version of Gluon, and this version cannot open it. Please update Gluon. Nothing is damaged")
        case .trialFormat: L("The file says that it was made with a prototype of Gluon. This version cannot open it. If you do not remember using the prototype, the file is damaged or was altered. Keep it and do not delete it")
        case .integrityFailure: L("Gluon stopped. The contents of the vault were altered, or they are damaged")
        case .revisionConflict: L("This was changed somewhere else first. Please open it again")
        case .rollbackRejected: L("Gluon stopped. The vault has gone back to an older state than the one seen before")
        case .anchorMissing: L("Gluon stopped. The record that shows whether this is the latest state is missing")
        case .anchorPending: L("Nothing can be saved now, because the record of the latest state could not be updated. Lock the vault and open it again")
        case .rotationInterrupted: L("The change of keys is not finished. Nothing can be saved until you start it again or undo it")
        case .passwordReused: L("This is the password you already have. Please choose a different one")
        case .notCommitted: L("It could not be saved. Nothing was changed")
        case .indeterminate: L("It is not certain that this was saved. Lock the vault, open it again, and check")
        case .resourceLimit: L("This is too large. Nothing was changed. Make it smaller and try again")
        case .sessionExpired: L("Gluon was locked. Please open it again")
        case .notFound: L("It was not found. Please choose the item again")
        case .alreadyExists: L("The same one is already there")
        case .busy: L("Something else is using the vault. Wait a moment, and then try again")
        case .randomUnavailable: L("No secure random numbers could be made. Nothing was changed. Please try again")
        case .storage: L("The disk cannot be read or written. Check that there is free space, and then try again")
        case .checkpointUnavailable: L("The record of the latest state cannot be checked now. The vault is not damaged. Wait a moment, and then try again")
        case .syncRefused: L("What came from the sync server does not fit together. Nothing was taken from it. Your vault is not affected")
        case .syncConflicting: L("The devices that share your vault contradict each other. Look at the list of devices, and remove any that you do not know")
        case .syncNotAllowed: L("This device cannot change that now. Wait until syncing has finished, or use the device that manages the list")
        case .badFolder: L("This folder cannot be written to. A folder inside the vault’s own folder cannot be chosen. For any other folder, check that the disk is connected and that Gluon is allowed under “Files & Folders” in “Privacy & Security” in System Settings")
        case .notConfirmed: L("It could not be confirmed that it is you, so nothing was done")
        case .promptOpen: L("Another question is open. Please finish that one first")
        case .tooManyCancels: L("The question was canceled several times in a row, or nobody answered. Wait 5 minutes, and then try again")
        case .cannotWatch: L("For safety the vault stays closed, because macOS does not tell Gluon when the screen is locked")
        case .passwordNeeded: L("Touch ID cannot open the vault now. Please enter your master password")
        case .unreachable: L("Gluon’s background helper cannot be reached")
        case .impostor: L("Another program claims to be Gluon. No secret was sent to it")
        case .outdated: L("Gluon’s background helper is another version than this window. Please register it again")
        case .tooManySites: L("You can add at most 3 sites at a time. Please save in several steps")
        case .openGluon: L("Open Gluon, unlock it with your master password, and then try again")
        case .badPage: L("This page cannot be filled in. Gluon only fills in pages that start with “https”")
        case .chooseOne: L("Several items fit this page. Please choose one")
        case .passkeyNotPossible: L("Gluon cannot make the kind of passkey that this site asks for")
        case .notGiven: L("Not given. Either the name is wrong, no rule fits, the limit was reached, the vault is locked, or it was not allowed. Which one it was is not shown here")
        case .noAnswer: L("No answer came back from the server. The request may still have arrived there")
        case .answerWithheld: L("The request was sent, but the answer cannot be given to you. It contains the secret, or it has a form that cannot be checked")
        case .noPhone: L("This Gluon was built without the feature for connecting a phone")
        case .phoneUnreachable: L("The relay server cannot be reached. Check your connection, and then try again")
        case .syncUnreachable: L("The sync server cannot be reached. What is on this Mac still works, and Gluon will try again")
        case .syncUnknown: L("The sync server does not know this vault. What is on this Mac still works. To sync again, stop syncing here and start afresh")
        case .syncShut: L("The sync server does not let this Mac in any more. It may have been removed on another device. What is on this Mac still works")
        case .syncFull: L("The sync server has no room for more. What is on this Mac still works")
        case .badSyncCode: L("This is not a code for adding a device, or it no longer works. Show a new one on the other device, and copy all of it")
        case .badSecretKey: L("The Secret Key or the password is wrong. Use the master password that your other devices had when you made the Secret Key")
        case .oldSecretKey: L("This Secret Key is no longer in use. Look for the newest one, or add this device from another one")
        case .tooManyTries: L("There were too many tries. Wait an hour, and then try again")
        case .leaksUnreachable: L("The list of leaked passwords cannot be reached. Gluon will try again")
        case .fileTooLarge: L("This is too large. A file can have up to 10 MB, and all files of the vault together up to 50 MB. Nothing was changed")
        case .passkeyUseless: L("This passkey cannot open Gluon, because the app that keeps it does not support that. Save the passkey in Apple’s Passwords instead")
        case .passkeyUnavailable: L("macOS could not use the passkey. Check your connection, and that the passkey is still in the Passwords app, and then try again. Your master password still works")
        case .unsigned: L("This Gluon is not signed, so it cannot open the vault")
        }
    }
}

public enum Kind: UInt64, CaseIterable, Identifiable, Sendable {
    case login = 1
    case note = 2
    case token = 3
    case sshKey = 4
    case card = 5
    case address = 6

    public var id: Self { self }
    public var name: String {
        switch self {
        case .login: L("Login")
        case .note: L("Notes")
        case .token: L("API Token")
        case .sshKey: L("SSH Key")
        case .card: L("Credit Card")
        case .address: L("Address")
        }
    }
}

public struct Site: Equatable, Sendable {
    public var url: String
    public var wholeSite: Bool

    public init(url: String, wholeSite: Bool = false) {
        (self.url, self.wholeSite) = (url, wholeSite)
    }
}

/// Asked of the agent itself. The vault has no such operations.
package enum AgentOp: UInt32, CaseIterable, Sendable {
    /// `[]` → `[build]`. Must never change, so that any two builds can tell that they differ.
    case hello = 1001
    /// `[again]` → `[situation, Touch ID works, session?, [operation, failure or 0, finished]?]`. `again`
    /// looks at the disk afresh. The last part is a change of keys whose end a window may not have heard.
    case look = 1002
    /// `[session, item, part, index]` → `[]`. Parts as for reveal, and 4 for the one-time code, which
    /// answers `[seconds left]`.
    case copy = 1003
    /// `[]` → `[session, status]`
    case unlockByTouch = 1004
    /// `[session]` → `[[time, process, [program...], [rule name]?, [item and field]?, result]...]`, the latest
    /// first. Results are those of `Use.Result`.
    case activity = 1005
    /// `[session]` → `[[kind, site, user name, item, [credential, user handle]?]...]`, as `Suggestion` reads it:
    /// what the window may give macOS to suggest. No titles and no secrets.
    case suggestions = 1020
    /// `[]` → `[]`. Takes back the question that this window caused. It counts as one without a yes.
    case withdraw = 1010
    /// `[on]` → `[]`. This window shows a new password or code that the owner is about to keep, or no longer does. Meanwhile
    /// idleness locks only after the agent's own limit, although the owner may have chosen less.
    case paper = 1011
    /// `[]` → `[idle minutes, Touch ID, menu bar, keys for the search, this Mac has Touch ID]`
    case rules = 1012
    /// `[idle minutes, Touch ID, menu bar, keys for the search]` → `[]`. Asks the owner before anything gets looser.
    case setRules = 1013
    /// `[]` → as `Backups` reads it: `[folder, usual, [seconds]?, items, failure or 0, late]`.
    case backups = 1014
    /// `[folder]` → `[]`. Empty for the usual one. Fails if nothing can be written there. macOS may ask first.
    case setBackupFolder = 1015
    /// `[]` → `[possible, [name]?, opens a locked vault]`. The phone that may answer for `vlt read`.
    case phone = 1016
    /// `[]` → `[code]`, to be read by the phone's camera.
    case startPairing = 1017
    /// `[]` → `[]`. Waits for the phone, and then asks the owner.
    case finishPairing = 1018
    /// `[]` → `[flag]`. Whether a phone has read the code already, for one that also joined the vault with it.
    case phoneThere = 1033
    /// `[]` → `[]`. Also ends a pairing that is not finished. Asks nothing: stopping must be easy.
    case removePhone = 1019
    /// `[session]` → `[state]`, as `SyncState` reads it.
    case sync = 1021
    /// `[session]` → `[code]`, for the screen only.
    case syncInvite = 1022
    /// `[session]` → `[hint?]`, for the picture beside that code. A phone finds out with it whether the owner types
    /// the same password there. None if no password opened the vault.
    case syncHint = 1034
    /// `[session]` → `[digits]`. Waits until another device has read the code.
    case syncMeet = 1023
    /// `[session]` → `[]`. Asks the owner, with the digits, and lets the other device in.
    case syncAdmit = 1024
    /// `[session, code]` → `[digits]`, on the new device. Waits for the other one.
    case syncJoin = 1025
    /// `[session]` → `[]`. Asks the owner, with the digits, and joins.
    case syncConfirm = 1026
    /// `[]` → `[]`. Ends what the four before it have begun, and the four for people below.
    case syncPart = 1027
    /// `[session]` → `[state]`, as `Sharing` reads it.
    case share = 1028
    /// `[session]` → `[code]`, for one other person.
    case shareInvite = 1029
    /// `[session]` → `[digits]`. Waits until that person has read the code.
    case shareMeet = 1030
    /// `[session, code]` → `[digits]`, on the other side. Waits for the one who showed the code.
    case shareJoin = 1031
    /// `[session, name]` → `[]`. Asks the owner, with the digits, and knows the person from now on. On both sides.
    case shareKeep = 1032
    /// `[session]` → `[[site, [item...]]?]`. The page that the owner searches for from Chrome, and what fits there.
    case searched = 1035
    /// `[session, item]` → `[]`. The owner chose it for that page. The agent goes on from there, with a question of its own.
    case fillSearched = 1036
    /// `[]` → `[]`. The search is closed, so the page gets nothing.
    case endSearch = 1037
    /// `[session]` → `[code]`. A new Secret Key, which opens nothing before `syncKeyMake`.
    case syncKeyNew = 1038
    /// `[session, code, password]` → `[]`. The password has to be that of the vault, so nothing else is asked.
    case syncKeyMake = 1039
    /// `[session]` → `[code]`. Asks the owner.
    case syncKeyShow = 1040
    /// `[session, code, password]` → `[]`, on the new device. Asks the owner, and joins the others.
    case syncKeyEnter = 1041
    /// `[session]` → `[[item...]]`: whose password is in a known leak. Asks a service on the internet about those that
    /// were not asked about today, so the window wants it only if the owner does.
    case leaks = 1042
    /// `[session]` → `[[vault...]]`: the vaults whose items this Mac fills in nowhere by itself.
    case quietSpaces = 1043
    /// `[session, vault, 1 | 0]` → `[]`.
    case setQuietSpace = 1044
    /// `[session, person, role, [item...]]` → `[]`. Asks the owner once for all of them.
    case shareMany = 1045
    /// `[]` → `[domain?, [passkey, salt]?]`. The domain that the owner's passkey for Gluon itself belongs to, if this build
    /// has one, and what to ask it for, if there is one that opens this vault.
    case ownPasskey = 1046
    /// `[session, password]` → `[salt]`. The first step of adding one: what to ask the new passkey for.
    case ownPasskeyNew = 1047
    /// `[session, passkey, secret]` → `[]`. What the passkey made of that salt opens this vault from now on, on this Mac.
    case ownPasskeyKeep = 1048
    /// `[secret]` → `[session, status]`
    case unlockByPasskey = 1049
    /// `[]` → `[]`. The passkey opens nothing here any more. Asks nothing: stopping must be easy.
    case ownPasskeyRemove = 1050
}

/// Asked by the programs that fill in pages, which can ask nothing else but `hello`. `wanted` is a `Wanted`.
/// `named` says what `page` is: 1 an address, 2 a host alone, as Safari sometimes gives it, 3 the address of
/// a suggestion of ours that macOS showed and the owner chose. That one always names its item too, and the
/// page itself is not known: macOS found that it fits. 4 is a frame in a page of another site: `page` is `[address, that site]`.
package enum FillOp: UInt32, CaseIterable, Sendable {
    /// `[wanted, named, page]` → `[ready, [[item, title, username]...]]`. Asks the owner nothing. The list
    /// is only for the extension; the browser's is always empty.
    case find = 2001
    /// `[wanted, named, page, item?]` → `[username, password]`, `[code, seconds left]`, or `[[name, value]...]`
    /// for a card or an address, after the owner said yes. Opens a locked vault by Touch ID first. The browser may not name an item: the agent lets
    /// the owner choose. The extension gets `chooseOne` if it named none and several fit.
    case fill = 2002

    // Only for the extension. A site is an rp id, exactly as the browser gave it after checking that the
    // page belongs to it. The agent cannot see the page.

    /// `[site, allowed]` → `[ready, [[item, credential, title, user name]...]]`. Asks the owner nothing.
    /// Allowed are the credential ids that the site takes, or none if it takes any.
    case findPasskeys = 2003
    /// `[site, client data hash, allowed, [item, credential]?]` → `[user handle, credential, authenticator
    /// data, signature]`, after the owner said yes to the site and the account. A locked vault is opened by
    /// Touch ID first, which is a question of its own. `chooseOne` if none was named and several fit.
    case signIn = 2004
    /// `[site, user name, user handle, excluded, algorithms]` → `[credential, attestation]`, after the owner
    /// said yes and the passkey is on disk. `alreadyExists`, also only after a yes, if the site excludes one
    /// that is here. Algorithms are COSE numbers without their minus sign.
    case createPasskey = 2005

    /// Only for the browser. `[named, page, user name, password]` → `[]`, after the owner said yes and what was
    /// typed there is on disk: as the new password of the item with this user name, or as a new item. Which of
    /// the two it was is not told. A locked vault is opened by Touch ID first, which is a question of its own.
    case save = 2006
    /// Only for the browser, after the owner pressed its button in the toolbar. `[wanted or 0, named, page]` → `[]`, or as
    /// for `fill`. Opens the search in Gluon's own window and waits for it. Only an item that fits the page can be filled
    /// in, after the owner said yes to it once more. With 0 there is nothing to fill in, and the page is empty.
    case search = 2007
    /// Only for the browser. As for `save`, for a password that was made there. Nobody is asked, and nothing that is
    /// saved changes: it only goes to those that were made. Not while the vault is locked.
    case made = 2008
}

/// Asked by `vlt`, which can ask nothing else but `hello`. There is no way to ask what there is. Everything
/// that ends without an answer ends in `notGiven`, whatever the reason.
package enum CliOp: UInt32, CaseIterable, Sendable {
    /// `[op://Gluon/item/field]` → `[text]`, after the owner said yes to exactly this. Only the
    /// owner's phone can open a locked vault for it, for this one answer.
    case read = 3001
    /// `[rule name, method, path and query, [[name, value]...], body]` → `[status, [[name, value]...], body]`,
    /// if a rule allows it. Asks nobody. `noAnswer` and `answerWithheld`: it may have been sent.
    case http = 3002
}

package enum Wanted: UInt64, Sendable {
    /// User name and password.
    case password = 1
    case code = 2
    // These belong to no site and fit every page, so the owner is always shown where they go.
    case card = 3
    case address = 4

    package var isOfNoSite: Bool { self == .card || self == .address }
}

/// A page in Chrome that the owner searches for, and which items fit there.
public struct SearchedPage: Equatable, Sendable {
    public let site: String
    let items: Set<Data>
    public var isFitted: Bool { !items.isEmpty }
}

/// What a page can hope for.
package enum Ready: UInt64, Sendable {
    case nothing = 0
    case yes = 1
    /// Touch ID opens it as part of filling. Whether anything fits is not known yet.
    case locked = 2
    /// Only Gluon's own window can open it.
    case openGluon = 3
}

/// What the list shows. Secrets are asked for one at a time.
public struct Item: Identifiable, Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public let name: String
        public let hidden: Bool
    }
    public struct Passkey: Equatable, Sendable {
        public let site: String
        public let user: String
    }

    public let id: Data
    public let revision: Data
    public let kind: Kind
    public let title: String
    public let username: String
    public let sites: [Site]
    public let hasSecret: Bool
    public let hasNotes: Bool
    public let hasCode: Bool
    public let fields: [Field]
    public let passkeys: [Passkey]
    public var rules: [Rule] = []
    /// For git and GitHub. Nil if this is no SSH key, or one that cannot sign here.
    public var publicKey: String?
    /// Its contents cannot be read. It can only be deleted.
    public var damaged = false
    public var shelf = Shelf()
}

/// How the owner keeps an item. Nobody it is shared with sees any of this.
public struct Shelf: Equatable, Sendable {
    public static let mostTags = 32, longestTag = 60
    public var favorite = false
    /// Out of the way: still to be read here, but filled in nowhere and given to no program.
    public var archived = false
    public var tags: [String] = []
    /// When each earlier password was replaced, the latest first.
    public var earlier: [Date] = []
    /// When it was put in the trash. It is deleted for good after `daysInTrash`.
    public var trashed: Date?
    /// The `id` of the `Space` that it is in. Empty is the one that everybody has.
    public var space = ""
    /// Nil where it is not known, as for what is from an earlier version.
    public package(set) var created: Date?
    public package(set) var changed: Date?
    /// What else was there before, the latest first.
    public package(set) var replaced: [Replaced] = []
    public static let daysInTrash = 30
    public init() {}

    /// Something other than the password that was changed or deleted.
    public struct Replaced: Equatable, Sendable {
        public enum What: UInt64, Sendable { case username = 1, notes = 2, field = 3 }
        public let what: What
        /// Of the field.
        public let name: String
        public let hidden: Bool
        public let until: Date
    }
    /// Filled in nowhere, and not among the others.
    public var isAway: Bool { archived || trashed != nil }
    public var hasEarlier: Bool { !earlier.isEmpty || !replaced.isEmpty }
}

/// One that belongs to an item.
public struct ItemFile: Identifiable, Equatable, Sendable {
    public let id: Data
    public let name: String
    /// In bytes.
    public let size: Int
    /// Not while another device is still sending it.
    public let whole: Bool

    /// What may have a place in a folder: whoever shares a vault with this one chose the name.
    public var safeName: String {
        let plain = String(name.visible.map { "/:".contains($0) ? "-" : $0 })
        return plain.allSatisfy { $0 == "." } || plain.hasPrefix(".") ? "file" + plain : plain
    }
    public var sizeText: String { ByteCountFormatStyle(style: .file, allowedUnits: .all, spellsOutZero: false, includesActualByteCount: false, locale: Texts.now.locale).format(Int64(size)) }

    /// As in the vault.
    public static let most = 10 << 20
}

/// A password that was made, whether or not it was ever saved.
public struct Made: Identifiable, Equatable, Sendable {
    public let id: Data
    /// What it was made for. May be empty.
    public let site: String
    public let date: Date
    /// For the questions of the agent.
    package var item: Item {
        Item(
            id: id, revision: Data(), kind: .login, title: site.isEmpty ? L("made in Gluon") : site, username: "", sites: [],
            hasSecret: true, hasNotes: false, hasCode: false, fields: [], passkeys: [])
    }
}

/// What the owner may want to change about a password. Told by the vault, which says nothing else of it.
public struct Review: Equatable, Sendable {
    /// Guessed too easily.
    public var isWeak = false
    /// How many other items have the same one.
    public var others = 0
    /// Its site takes one-time codes, and there is neither one nor a passkey here.
    public var lacksCode = false
    /// It is in a known leak. Only if the owner lets Gluon ask.
    public var isLeaked = false
    public init(isWeak: Bool = false, others: Int = 0, lacksCode: Bool = false, isLeaked: Bool = false) { (self.isWeak, self.others, self.lacksCode, self.isLeaked) = (isWeak, others, lacksCode, isLeaked) }
    /// A code is an offer, and nothing is wrong without it.
    public var needsAttention: Bool { isWeak || others > 0 || isLeaked }
}

/// Lets an item be used without a question. Only the owner's yes makes one, and every edit of the item ends it.
public struct Rule: Identifiable, Equatable, Sendable {
    public enum Allows: Equatable, Sendable {
        /// Signatures for git by the SSH key. The key signs only a hash, so there is no limit to set on the
        /// repository or the program. Tags are included.
        case signGit
        /// Requests over HTTPS that carry the item's secret. Whoever asks for one gets the answer, never the
        /// secret.
        case http(Http)
    }
    public struct Http: Equatable, Sendable {
        /// In the order of their bits in messages.
        public enum Method: String, CaseIterable, Sendable {
            case get = "GET", head = "HEAD", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE"
        }
        public enum Auth: Equatable, Sendable {
            /// `Authorization: Bearer <secret>`
            case bearer
            /// `Authorization: Basic <user name and secret>`
            case basic
            /// The secret alone, in a header of this name.
            case header(String)
        }
        /// A name with a dot in it, in small letters. No address and no `localhost`.
        public var host: String
        public var port: Int
        public var methods: Set<Method>
        /// One path, or all below it if it ends with `/*`. What follows a `?` is not limited.
        public var path: String
        public var auth: Auth
        /// In bytes, up to 1 MiB.
        public var maxBody: Int

        public init(host: String, port: Int = 443, methods: Set<Method> = [.get], path: String, auth: Auth = .bearer, maxBody: Int = 64 * 1024) {
            (self.host, self.port, self.methods, self.path, self.auth, self.maxBody) = (host, port, methods, path, auth, maxBody)
        }

        fileprivate init(_ p: inout Parts) throws {
            (host, port) = (try p.text(), try p.count())
            let bits = try p.number()
            methods = Set(Method.allCases.enumerated().filter { bits & 1 << $0.offset != 0 }.map(\.element))
            path = try p.text()
            var how = try Parts(try p.next())
            auth = switch try how.number() {
            case 1: .bearer
            case 2: .basic
            case 3: .header(try how.text())
            default: throw BadMessage()
            }
            maxBody = try p.count()
        }
        fileprivate var values: [Value] {
            let bits = Method.allCases.enumerated().reduce(UInt64(0)) { methods.contains($1.element) ? $0 | 1 << $1.offset : $0 }
            let how: [Value] = switch auth {
            case .bearer: [.number(1)]
            case .basic: [.number(2)]
            case .header(let name): [.number(3), .text(name)]
            }
            return [.text(host), .number(UInt64(clamping: port)), .number(bits), .text(path), .list(how), .number(UInt64(clamping: maxBody))]
        }
    }
    public static let usualPerHour = 120
    /// How long a yes lasts. The vault has the same number.
    public static let days = 30

    /// Empty until it is saved.
    public let id: Data
    public var name: String
    /// In any hour, 1 to 1000.
    public var perHour: Int
    public var allows: Allows
    /// The vault sets it with every yes, `days` from then. Nil also for one from before there was an end.
    public package(set) var until: Date?

    public init(name: String, perHour: Int = Rule.usualPerHour, allows: Allows) {
        (id, self.name, self.perHour, self.allows) = (Data(), name, perHour, allows)
    }
    package init(_ p: inout Parts) throws {
        (id, name, perHour) = (try p.bytes(), try p.text(), try p.count())
        var what = try Parts(try p.next())
        allows = switch try what.number() {
        case 1: .signGit
        case 2: .http(try Http(&what))
        default: throw BadMessage()
        }
        guard what.isEmpty else { throw BadMessage() }
        // The window hears of the end. Nobody asks for one.
        guard !p.isEmpty else { return }
        var end = try Parts(try p.next())
        if !end.isEmpty { until = Date(timeIntervalSince1970: Double(try end.number())) }
        guard end.isEmpty else { throw BadMessage() }
    }

    var value: Value {
        let what: [Value] = switch allows {
        case .signGit: [.number(1)]
        case .http(let h): [.number(2)] + h.values
        }
        return .list([.bytes(id), .text(name), .number(UInt64(clamping: perHour)), .list(what)])
    }
}

/// What a program outside got or was refused, by a rule or by the owner. Kept only in the agent's memory.
public struct Use: Equatable, Sendable {
    public enum Result: UInt64, Sendable {
        case signed = 1
        case notForGit = 2
        case noRule = 3
        case tooMany = 4
        case notUnderstood = 5
        // From the agent. The vault does not know these.
        case locked = 6
        case failed = 7
        // The vault knows this one again.
        case notInRule = 8
        case sent = 9
        case withheld = 10
        case noAnswer = 11
        case read = 12
        case noSuchField = 13
        case notConfirmed = 14
        /// From the vault.
        case ended = 15

        /// Nothing left the vault.
        public var refused: Bool {
            switch self {
            case .signed, .sent, .withheld, .noAnswer, .read: false
            case .notForGit, .noRule, .tooMany, .notUnderstood, .locked, .failed, .notInRule, .noSuchField, .notConfirmed, .ended: true
            }
        }
        public var message: String {
            switch self {
            case .signed: L("Signed")
            case .notForGit: L("Refused, because it was not a Git signature (such as a sign-in to a server)")
            case .noRule: L("Refused, because no rule fits")
            case .tooMany: L("Refused, because the limit for one hour was reached")
            case .notUnderstood: L("Refused, because this kind of request is not supported")
            case .locked: L("Refused, because the vault was locked")
            case .failed: L("Refused, because the vault could not be read")
            case .notInRule: L("Refused, because no rule allows sending it this way")
            case .sent: L("Sent with the secret, and the answer was handed over")
            case .withheld: L("Sent with the secret, but the answer was held back, because it contained the secret or could not be checked")
            case .noAnswer: L("Sending with the secret was tried, but no answer came back")
            case .read: L("Allowed, and the contents were handed over")
            case .noSuchField: L("Refused, because no item or field has that name, or more than one does")
            case .notConfirmed: L("Not allowed, so the contents were not handed over")
            case .ended: L("Refused, because the \(Rule.days) days of the rule are over. It can be renewed on the page of the item")
            }
        }
    }

    public let time: Date
    public let process: Int
    /// The caller, then whoever started it, as they call themselves. A hint and no proof.
    public let programs: [String]
    /// As it was called then.
    public let rule: String?
    /// The item, and for `read` also the field, as in the agent's questions. Nil if none was found.
    public let about: String?
    public let result: Result

    package init(time: Date, process: Int, programs: [String], rule: String?, about: String?, result: Result) {
        (self.time, self.process, self.programs, self.rule, self.about, self.result) = (time, process, programs, rule, about, result)
    }
    package init(_ p: inout Parts) throws {
        (time, process) = (Date(timeIntervalSince1970: Double(try p.number())), try p.count())
        (programs, rule, about) = (try p.texts(), try p.texts().first, try p.texts().first)
        guard let result = Result(rawValue: try p.number()) else { throw BadMessage() }
        self.result = result
    }
    package var value: Value {
        .list([
            .number(UInt64(max(0, time.timeIntervalSince1970))), .number(UInt64(max(0, process))), .list(programs.map(Value.text)),
            .maybe(rule.map(Value.text)), .maybe(about.map(Value.text)), .number(result.rawValue),
        ])
    }
}

/// A vault on this disk that is not accepted as it is.
public struct Rescuable: Identifiable, Equatable, Sendable {
    public let place: Data
    public let changed: Date
    public let inUse: Bool
    public var id: Data { place }
}

public struct Found: Equatable, Sendable {
    public let items: Int
    /// Cannot be read, and will not be moved.
    public let lost: Int
    public let changes: Int
}

public enum SecretPart: Hashable, Sendable {
    case secret, notes
    case field(Int)
    /// A password from before, the latest first.
    case earlier(Int)
    /// Something else from before, the latest first.
    case replaced(Int)

    var values: [Value] {
        switch self {
        case .secret: [.number(1), .number(0)]
        case .notes: [.number(2), .number(0)]
        case .field(let i): [.number(3), .number(UInt64(i))]
        case .earlier(let i): [.number(6), .number(UInt64(i))]
        case .replaced(let i): [.number(7), .number(UInt64(i))]
        }
    }
}

/// What is nil stays as it is, so nothing hidden has to be read to change something else.
public struct Patch: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public enum Content: Equatable, Sendable {
            case kept(Int)
            case new(String)
        }
        public var name: String
        public var hidden: Bool
        public var content: Content

        public init(name: String, hidden: Bool, content: Content) {
            (self.name, self.hidden, self.content) = (name, hidden, content)
        }
    }

    public var title: String?
    public var username: String?
    public var secret: String?
    /// Empty removes it.
    public var oneTimeCode: String?
    public var sites: [Site]?
    public var notes: String?
    public var fields: [Field]?
    public var removedPasskeys: [Int] = []

    public init() {}

    package var value: Value {
        func text(_ s: String?) -> Value { .maybe(s.map(Value.text)) }
        return .list([
            text(title), text(username), text(secret), text(oneTimeCode),
            .maybe(sites.map { .list($0.map { .list([.text($0.url), .flag($0.wholeSite)]) }) }),
            text(notes),
            .maybe(fields.map { .list($0.map { f in
                let (from, new): (Value?, Value?) = switch f.content {
                case .kept(let i): (.number(UInt64(i)), nil)
                case .new(let s): (nil, .text(s))
                }
                return .list([.text(f.name), .flag(f.hidden), .maybe(from), .maybe(new)])
            }) }),
            .list(removedPasskeys.map { .number(UInt64($0)) }),
        ])
    }
}

public enum Credential: Sendable {
    case password(String)
    case recoveryCode(String)

    var values: [Value] {
        switch self {
        case .password(let s): [.number(1), .text(s)]
        case .recoveryCode(let s): [.number(2), .text(s)]
        }
    }
}

extension String {
    /// Has letters that need an input method or another alphabet. A field that hides them takes neither.
    public var needsEye: Bool {
        unicodeScalars.contains { $0.value >= 0x2E80 || $0.value >= 0x370 && $0.properties.isAlphabetic && !(0x1E00...0x1EFF).contains($0.value) }
    }
    /// After a password was wrong. Says nothing about the one that was typed.
    public static var eyeHint: String { L("A password with characters such as Japanese ones can be typed after you show it with the eye button.") }
}

public enum Situation: UInt64, Sendable {
    case nothingYet = 0
    case ready = 1
    case needsRescue = 2
    case trial = 3
    case newer = 4
}

public enum Status: UInt64, Sendable {
    case normal = 0
    case unconfirmed = 1
    case interrupted = 2
    case replaced = 3
}

public enum Freshness: UInt64, Sendable {
    case unknown = 0
    case matchesKnown = 1
    case differsFromKnown = 2

    public var message: String {
        switch self {
        case .unknown: L("It is not known whether this is the latest state")
        case .matchesKnown: L("Same as the latest state of this vault")
        case .differsFromKnown: L("Different from the latest state of this vault. It may be old")
        }
    }
}

public struct Report: Equatable, Sendable {
    public let items: Int
    public let freshness: Freshness
}

/// How hard a password is to guess, from 0 (at once) to 4, and whether it may protect a vault.
public struct Strength: Equatable, Sendable {
    public let score: Int
    public let isEnough: Bool
}

public struct ImportPreview: Equatable, Sendable {
    /// What the owner chooses from. Nothing secret is in it.
    public let items: [Named]
    public let archived: Int
    /// What does not come along as it was.
    public let left: [Left]
    /// The first rows of a CSV file that were left out, as a spreadsheet counts them.
    public let rows: [Int]

    public struct Named: Equatable, Sendable {
        public let title: String
        public let username: String
        public let site: String
        public let twin: Twin
    }
    /// Another item with the same site and the same user name.
    public enum Twin: UInt64, Sendable { case alone, here, earlier }
    public struct Left: Equatable, Sendable {
        let reason: UInt64
        public let count: Int
        /// Kept as an extra field, only not in its place.
        public var isKept: Bool { reason == 3 || reason == 4 }
        /// Whole items, each of which was a row of a CSV file.
        public var isWhole: Bool { reason == 7 || reason == 8 }
        public var name: String {
            switch reason {
            case 1: L("Files that are too large, or too many, or missing in the export")
            case 2: L("Old passwords beyond the latest 20")
            case 3: L("One-time code setups that could not be read")
            case 4: L("Second and further one-time codes")
            case 5: L("Fields of an unknown kind")
            case 6: L("Tags that are too long or too many")
            case 7: L("Items that are too large")
            case 8: L("Item That Cannot Be Read")
            default: L("Other")
            }
        }
    }
}
