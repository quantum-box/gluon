import Foundation
import GluonCore

/// The command `vlt`: reads what was typed, asks the agent, and writes what it answers.
enum CLI {
    static let bodyMax = 1024 * 1024

    static var usage: String { L("""
        Usage:
          vlt read op://Gluon/<item name>/<field name>
              Prints one field as text. Gluon asks you to confirm every time.
              Field names: password (login), credential (API token), username, notesPlain, one-time password, or the name of an extra field
          vlt run [--env-file <file>]... -- <command> [argument]...
              Starts the command with secrets in its environment, in place of every variable that is an op://… reference.
              Gluon asks you once for each reference. The command can see the secrets, and so can whoever sees its output
              --env-file  also use the NAME=value lines of this file
          vlt http <rule name> <method> <path> [-H 'Name: value']... [--stdin] [-i]
              Gluon adds the secret, sends the request, and prints only the answer. First allow a rule in Gluon’s window.
              --stdin  read the content from standard input (up to 1 MB)
              -i       also print the status number and the headers
        Exit status: 0 success, 1 not given, 2 wrong usage, 3 the server answered with 400 or higher
        After vlt run has started a command, the exit status is the command’s own
        """) }

    enum Command: Equatable {
        case read(String)
        case http(CLIClient.Request, stdin: Bool, whole: Bool)
        case run(files: [String], command: [String])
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
        case "run":
            var files = [String]()
            while let word = words.popFirst(), word != "--" {
                guard word == "--env-file", let file = words.popFirst() else { return nil }
                files.append(file)
            }
            // Empty also without a `--`.
            return words.isEmpty ? nil : .run(files: files, command: Array(words))
        default:
            return nil
        }
    }

    /// Returns how to exit.
    static func run(
        _ words: [String], input: FileHandle, output: FileHandle, errors: FileHandle, _ client: CLIClient,
        environment: [[UInt8]] = Running.current, start: Running.Start = { Running.start($0, $1) }
    ) -> Int32 {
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
                    say(L("The content can be at most 1 MB. Nothing was sent"))
                    return 2
                }
                let a = try client.http(.init(rule: r.rule, method: r.method, target: r.target, headers: r.headers, body: body))
                let head = "\(a.status)\n" + a.headers.map { "\($0.name): \($0.value)\n" }.joined() + "\n"
                try output.write(contentsOf: Data((whole ? head : "").utf8) + a.body)
                if a.status < 400 { return 0 }
                say(L("Answer of the server: \(a.status)"))
                return 3
            case .run(let files, let command):
                var added = [Running.Variable]()
                for file in files {
                    guard let text = try? String(contentsOf: URL(filePath: file), encoding: .utf8) else {
                        say(L("The file “\(file)” cannot be read. Nothing was started"))
                        return 2
                    }
                    do { added += try Running.variables(in: text) } catch let bad as Running.BadLine {
                        say(L("Line \(bad.number) of “\(file)” cannot be read as NAME=value. Nothing was started"))
                        return 2
                    }
                }
                let status = start(command, try Running.environment(environment, added, read: client.read))
                if status == 126 || status == 127 { say(L("“\(command[0])” could not be started")) }
                return status
            }
        } catch let e as Running.Withheld {
            say((e.why as? Failure ?? .unreachable).message)
            say(L("There is no secret for the variable “\(e.name)”, so nothing was started"))
            return 1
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
