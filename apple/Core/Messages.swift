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
}

public enum Failure: Int32, Error, CaseIterable, Sendable {
    case badRequest = 1
    case weakPassword = 2
    case badOneTimeCode = 3
    case notAnExport = 4
    case notABackup = 5
    case badSite = 6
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

    public var message: String {
        switch self {
        case .badRequest, .requestIdReused, .notAllowed: "アプリの内部エラーです。何も変えていません"
        case .weakPassword: "パスワードが弱すぎます。12文字以上の、推測されにくいものにしてください"
        case .badOneTimeCode: "ワンタイムコードの設定を読めません。サイトに出ている設定キーを、そのまま貼り付けてください"
        case .notAnExport: "1Passwordの書き出しファイル（.1pux）として読めません"
        case .notABackup: "選んだファイルは、Gluonのバックアップではないか、壊れています。保管庫には影響ありません"
        case .badSite: "サイトのアドレスは「https://example.com」の形で書いてください。「自動入力を、同じサイト全体で使う」は、登録されたドメインのときだけ選べます"
        case .unlockFailed: "開けません。パスワードか復旧コードが違うか、保管庫が壊れています"
        case .recoveryNotConfigured: "復旧コードは登録されていません"
        case .codeMistyped: "復旧コードの打ち間違いです。何も変えていません"
        case .unsupportedFormat: "このGluonでは開けない形式です。新しいGluonで開いてください"
        case .integrityFailure: "止めました。保管庫の中身が書き換えられているか、壊れています"
        case .revisionConflict: "ほかの場所で先に変更されました。開き直してください"
        case .rollbackRejected: "止めました。保管庫が、前に見たものより古い状態に戻っています"
        case .anchorMissing: "止めました。最新かどうかを確かめる控えがありません"
        case .anchorPending: "控えを更新できていないため、今は保存できません。一度ロックして開き直してください"
        case .rotationInterrupted: "鍵の入れ替えが途中です。やり直すか取り消すまで保存できません"
        case .passwordReused: "今までと同じパスワードです。違うものにしてください"
        case .notCommitted: "保存できませんでした。何も変えていません"
        case .indeterminate: "保存できたか確認できません。一度ロックして開き直し、中身を見てください"
        case .resourceLimit: "大きすぎます。何も変えていません。小さくして、もう一度試してください"
        case .sessionExpired: "ロックされました。もう一度開いてください"
        case .notFound: "見つかりません。項目を選び直してください"
        case .alreadyExists: "同じものがもうあります"
        case .busy: "ほかの処理が保管庫を使っています。少し待ってからやり直してください"
        case .randomUnavailable: "安全な乱数を作れません。何も変えていません。もう一度試してください"
        case .storage: "ディスクを読み書きできません。空きを確かめて、もう一度試してください"
        case .checkpointUnavailable: "今は控えを確かめられません。保管庫が壊れたわけではありません。少し待ってから、もう一度試してください"
        case .notConfirmed: "本人の確認ができなかったので、何もしていません"
        case .promptOpen: "ほかの確認が出ています。先にそちらを終えてください"
        case .tooManyCancels: "確認が続けて取り消されたか、答えがありませんでした。5分たってから、もう一度試してください"
        case .cannotWatch: "画面のロックなどをMacから知らせてもらえないため、安全のため開けません"
        case .passwordNeeded: "今はTouch IDで開けません。マスターパスワードを入れてください"
        case .unreachable: "Gluonの常駐につながりません"
        case .impostor: "別のプログラムがGluonを名乗っています。秘密は送っていません"
        case .outdated: "Gluonの常駐が、画面とは違う版です。登録し直してください"
        case .tooManySites: "サイトは、一度に3つまで足せます。何回かに分けて保存してください"
        case .openGluon: "Gluonを開いて、マスターパスワードでロックを解除してから、もう一度試してください"
        case .badPage: "このページには入力できません。「https」で始まるページだけに入力します"
        case .chooseOne: "このページに合う項目がいくつもあります。どれかを選んでください"
        case .unsigned: "このGluonは署名されていないので、保管庫を開けません"
        }
    }
}

public enum Kind: UInt64, CaseIterable, Identifiable, Sendable {
    case login = 1
    case note = 2
    case token = 3
    case sshKey = 4

    public var id: Self { self }
    public var name: String {
        switch self {
        case .login: "ログイン"
        case .note: "メモ"
        case .token: "APIトークン"
        case .sshKey: "SSH鍵"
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
    /// `[]` → `[]`. Takes back the question that this window caused. It counts as one without a yes.
    case withdraw = 1010
    /// `[on]` → `[]`. This window shows what the owner is copying onto paper, or no longer does. Meanwhile
    /// idleness locks only after the agent's own limit, although the owner may have chosen less.
    case paper = 1011
    /// `[]` → `[idle minutes, Touch ID, menu bar, this Mac has Touch ID]`
    case rules = 1012
    /// `[idle minutes, Touch ID, menu bar]` → `[]`. Asks the owner before anything gets looser.
    case setRules = 1013
}

/// Asked by the programs that fill in pages, which can ask nothing else but `hello`. `wanted` is a `Wanted`.
/// `named` says what `page` is: 1 an address, 2 a host alone, as Safari sometimes gives it.
package enum FillOp: UInt32, CaseIterable, Sendable {
    /// `[wanted, named, page]` → `[ready, [[item, title, username]...]]`. Asks the owner nothing. The list
    /// is only for the extension; the browser's is always empty.
    case find = 2001
    /// `[wanted, named, page, item?]` → `[username, password]` or `[code, seconds left]`, after the owner
    /// said yes. Opens a locked vault by Touch ID first. The browser may not name an item: the agent lets
    /// the owner choose. The extension gets `chooseOne` if it named none and several fit.
    case fill = 2002
}

package enum Wanted: UInt64, Sendable {
    /// User name and password.
    case password = 1
    case code = 2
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
    /// Its contents cannot be read. It can only be deleted.
    public var damaged = false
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

    var values: [Value] {
        switch self {
        case .secret: [.number(1), .number(0)]
        case .notes: [.number(2), .number(0)]
        case .field(let i): [.number(3), .number(UInt64(i))]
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

    var value: Value {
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

public enum Situation: UInt64, Sendable {
    case nothingYet = 0
    case ready = 1
    case needsRescue = 2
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
        case .unknown: "最新かどうかは分かりません"
        case .matchesKnown: "この保管庫の最新の状態と同じです"
        case .differsFromKnown: "この保管庫の最新の状態とは違います。古い可能性があります"
        }
    }
}

public struct Report: Equatable, Sendable {
    public let items: Int
    public let freshness: Freshness
}

public struct ImportPreview: Equatable, Sendable {
    public let items: Int
    public let archived: Int
    /// What does not come along as it was.
    public let left: [Left]

    public struct Left: Equatable, Sendable {
        let reason: UInt64
        public let count: Int
        /// Kept as an extra field, only not in its place.
        public var isKept: Bool { reason == 3 || reason == 4 }
        public var name: String {
            switch reason {
            case 1: "ファイル・添付"
            case 2: "古いパスワードの履歴"
            case 3: "読めなかったワンタイムコードの設定"
            case 4: "2つ目以降のワンタイムコード"
            case 5: "知らない種類の欄"
            case 6: "タグ・お気に入り"
            case 7: "大きすぎる項目"
            case 8: "読めない項目"
            default: "そのほか"
            }
        }
    }
}
