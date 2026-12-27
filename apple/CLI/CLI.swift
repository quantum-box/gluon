import Foundation
import GluonCore

/// The command `vlt`: reads what was typed, asks the agent, and writes what it answers.
enum CLI {
    static let bodyMax = 1024 * 1024

    static let usage = """
        使い方:
          vlt read op://Gluon/<項目の名前>/<欄の名前>
              1つの欄を文字で出します。毎回、Gluonが確認の画面を出します。
              欄の名前: password（ログイン）、credential（APIトークン）、username、notesPlain、one-time password、追加の欄の名前
          vlt http <ルールの名前> <メソッド> <パス> [-H '名前: 値']... [--stdin] [-i]
              Gluonが秘密を付けて送り、答えだけを出します。先に、Gluonの画面でルールを許可しておきます。
              --stdin  本文を標準入力から読む（1MBまで）
              -i       状態の番号とヘッダーも出す
        終わり方の番号: 0 成功、1 渡せない、2 使い方の間違い、3 サーバーが400以上で答えた
        """

    enum Command: Equatable {
        case read(String)
        case http(CLIClient.Request, stdin: Bool, whole: Bool)
    }

    static func parse(_ words: [String]) -> Command? {
        var words = words[...]
        switch words.popFirst() {
        case "read":
            guard words.count == 1, let reference = words.first, reference.hasPrefix("op://") else { return nil }
            return .read(reference)
        case "http":
            guard words.count >= 3, let rule = words.popFirst(), let method = words.popFirst(), let target = words.popFirst() else { return nil }
            var (headers, stdin, whole) = ([CLIClient.Header](), false, false)
            while let word = words.popFirst() {
                switch word {
                case "-H":
                    guard let parts = words.popFirst()?.split(separator: ":", maxSplits: 1), parts.count == 2 else { return nil }
                    headers.append(.init(name: String(parts[0]), value: parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " "))))
                case "--stdin": stdin = true
                case "-i": whole = true
                default: return nil
                }
            }
            return .http(.init(rule: rule, method: method, target: target, headers: headers), stdin: stdin, whole: whole)
        default:
            return nil
        }
    }

    /// Returns how to exit.
    static func run(_ words: [String], input: FileHandle, output: FileHandle, errors: FileHandle, _ client: CLIClient) -> Int32 {
        func say(_ s: String) { try? errors.write(contentsOf: Data((s + "\n").utf8)) }
        guard let command = parse(words) else {
            say(usage)
            return 2
        }
        do {
            switch command {
            case .read(let reference):
                try output.write(contentsOf: Data((try client.read(reference) + "\n").utf8))
                return 0
            case .http(let r, let stdin, let whole):
                let body = stdin ? try read(input) : Data()
                guard let body else {
                    say("本文は1MBまでです。何も送っていません")
                    return 2
                }
                let a = try client.http(.init(rule: r.rule, method: r.method, target: r.target, headers: r.headers, body: body))
                let head = "\(a.status)\n" + a.headers.map { "\($0.name): \($0.value)\n" }.joined() + "\n"
                try output.write(contentsOf: Data((whole ? head : "").utf8) + a.body)
                if a.status < 400 { return 0 }
                say("サーバーの答え: \(a.status)")
                return 3
            }
        } catch {
            say((error as? Failure ?? .unreachable).message)
            return 1
        }
    }

    private static func read(_ input: FileHandle) throws -> Data? {
        var all = Data()
        while let more = try input.read(upToCount: bodyMax + 1 - all.count), !more.isEmpty { all += more }
        return all.count <= bodyMax ? all : nil
    }
}
