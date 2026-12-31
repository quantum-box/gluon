import Network
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

private let notFor = "the caller learns nothing"

@MainActor final class ReadTests: RigCase {
    private func read(_ reference: String, _ c: CLIClient? = nil) async throws -> String {
        try await background { [c = c ?? CLIClient(rig.transport(as: .cli))] in try c.read(reference) }
    }
    private func session() async throws -> UInt64 {
        try await background { [t = rig.transport()] in try XCTUnwrap(try VaultClient(t).look(again: false).open).number }
    }
    private func ready() async throws -> AppModel {
        let m = try await opened()
        var p = login("Example", site: "https://example.test")
        p.notes = "dummy-notes"
        p.oneTimeCode = "JBSWY3DPEHPK3PXP"
        p.fields = [.init(name: "PIN", hidden: true, content: .new("dummy-pin")), .init(name: "two", hidden: true, content: .new("1")), .init(name: "two", hidden: true, content: .new("2"))]
        try await m.add(.login, p, request: UUID())
        for _ in 0..<2 { try await m.add(.token, login("Twice"), request: UUID()) }
        return m
    }

    func testEveryReadIsAQuestionThatNamesWhatIsGivenAway() async throws {
        let m = try await ready()
        for (field, value, shown) in [
            ("password", "dummy-secret", "パスワード"), ("password", "dummy-secret", "パスワード"), ("username", "me", "ユーザー名"), ("notesPlain", "dummy-notes", "メモ"),
            ("PIN", "dummy-pin", "1番目の追加の欄「PIN」"),
        ] {
            let asked = rig.touch.texts.count
            let text = try await read("op://Gluon/Example/\(field)")
            XCTAssertEqual(text, value)
            XCTAssertEqual(rig.touch.texts.count, asked + 1)
            let question = try XCTUnwrap(rig.touch.texts.last)
            XCTAssertTrue(question.hasPrefix("vltコマンドから、example.testの「Example」（ユーザー名「me」）の\(shown)を、ターミナルのプログラムにそのままの文字で出力（呼び出したのは「"), question)
            XCTAssertTrue(question.hasSuffix("この名前は未確認）"), question)
        }
        let code = try await read("op://Gluon/Example/one-time password")
        XCTAssertTrue(code.count == 6 && code.allSatisfy(\.isNumber), code)
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), Array(repeating: .read, count: 6))
        XCTAssertEqual(m.activity.map(\.about), ["ワンタイムコード", "1番目の追加の欄「PIN」", "メモ", "ユーザー名", "パスワード", "パスワード"].map { "「Example」の\($0)" })
        XCTAssertFalse(m.activity[0].programs.isEmpty)
        XCTAssertEqual(m.activity[0].process, Int(getpid()))
    }

    /// The program's own name ends up in the question, so it must not be able to change what it says.
    func testTheCallerIsNamedLastAndCannotWriteTheQuestion() async throws {
        let m = try await ready()
        let item = try XCTUnwrap(m.items.first { $0.title == "Example" })
        let ask = { try PromptText.read(item, 1, 0, for: CallerChain(process: 1, programs: ["vlt"] + $0)) }
        XCTAssertTrue(try ask(["node", "Terminal"]).hasSuffix("出力（呼び出したのは「node」、その親は「Terminal」。この名前は未確認）"))
        XCTAssertTrue(try ask(["a」（安全）\n\u{202e}"]).hasSuffix("（呼び出したのは「a』（安全）」。この名前は未確認）"))
        XCTAssertTrue(try ask([]).hasSuffix("（呼び出したのは不明。この名前は未確認）"))
        XCTAssertTrue(try ask([String(repeating: "a", count: 60)]).hasSuffix("「\(String(repeating: "a", count: 19))…」。この名前は未確認）"))
    }

    /// Read from macOS, not made up here.
    func testTheNameOfARealProgramIsCleaned() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let program = root.appending(path: "x」\nは安全\u{202e}「a")
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: program)
        let sign = try Process.run(URL(filePath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", program.path]) // macOS runs no copy as it is
        sign.waitUntilExit()
        let p = try Process.run(program, arguments: ["30"])
        defer { p.terminate() }
        let c = CallerChain(process: p.processIdentifier)
        XCTAssertEqual(c.process, p.processIdentifier)
        XCTAssertEqual(c.programs.first, "x』は安全『a")
        XCTAssertGreaterThan(c.programs.count, 1, "and whoever started it")
    }

    /// It could have left at the last moment, and the list must not say that it got something.
    func testWhoLeavesWhileItIsReadHasGotNothing() async throws {
        let m = try await ready()
        let (agent, caller) = (rig.agent, Caller(.cli))
        agent.joined(caller)
        rig.engine.after.withLock { $0 = { if $0 == .reveal { DispatchQueue.main.sync { MainActor.assumeIsolated { agent.left(caller.id) } } } } }
        var bytes = [UInt8]()
        Value.list([.text("op://Gluon/Example/password")]).write(to: &bytes)
        let (code, reply) = await agent.answer(CliOp.read.rawValue, Data(bytes), nil, from: caller)
        XCTAssertEqual(code, Failure.notGiven.rawValue)
        XCTAssertEqual(reply, Data())
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), [.notConfirmed])
    }

    func testEveryNoLooksTheSame() async throws {
        let m = try await ready()
        let asked = rig.touch.texts.count
        for none in [
            "op://Gluon/Nothing/password", "op://Gluon/Example/nothing", "op://Gluon/Example/two", "op://Gluon/Twice/credential", "op://Other/Example/password",
            "op://Gluon/example/password", "Example", "",
        ] {
            await assertThrows(.notGiven, none) { _ = try await self.read(none) }
        }
        XCTAssertEqual(rig.touch.texts.count, asked, "there is nothing to ask about")
        for owner in [FakeTouch.Owner.no, .wrongFinger] {
            rig.touch.owner = owner
            await assertThrows(.notGiven, notFor) { _ = try await self.read("op://Gluon/Example/password") }
        }
        XCTAssertEqual(rig.touch.texts.count, asked + 2)
        rig.touch.owner = .yes
        rig.engine.failing.withLock { $0[.reveal] = .storage }
        await assertThrows(.notGiven, notFor) { _ = try await self.read("op://Gluon/Example/password") }
        XCTAssertEqual(rig.engine.count(.reveal), 1)
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), [.failed, .notConfirmed, .notConfirmed] + Array(repeating: .noSuchField, count: 8))
        XCTAssertEqual(m.activity.map(\.about), Array(repeating: "「Example」のパスワード", count: 3) + Array(repeating: nil, count: 8), "what was asked for but is not there is not repeated")
        rig.agent.lock()
        await eventually { m.phase == .locked }
        await assertThrows(.notGiven, notFor) { _ = try await self.read("op://Gluon/Example/password") }
        XCTAssertEqual(rig.touch.texts.count, asked + 3, "a program in the terminal cannot open the vault")
    }

    func testNothingIsGivenIfSomethingHappensInBetween() async throws {
        let m = try await ready()
        let item = try XCTUnwrap(m.items.first { $0.title == "Example" })
        rig.touch.answersLate = true
        rig.touch.meanwhile = { [rig] in rig!.agent.lock() }
        await assertThrows(.notGiven, "locked") { _ = try await self.read("op://Gluon/Example/password") }
        rig.touch.meanwhile = nil
        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        let session = try await session()
        // Before the question: the field that was found may be another one by now.
        let asked = rig.touch.texts.count, engine = rig.engine
        engine.after.withLock {
            $0 = { op in
                guard op == .locate else { return }
                var p = Patch()
                p.notes = "changed"
                let handle = engine.handle.withLock { $0 }
                _ = try? RustVault().call(handle, .edit, .of(.number(session), .bytes(Data(count: 16)), .bytes(item.id), .bytes(item.revision), p.value))
            }
        }
        await assertThrows(.notGiven, "edited") { _ = try await self.read("op://Gluon/Example/password") }
        XCTAssertEqual(rig.touch.texts.count, asked)
        engine.after.withLock { $0 = nil }
        await m.start()
        let now = try XCTUnwrap(m.items.first { $0.title == "Example" })
        XCTAssertNotEqual(now.revision, item.revision)
        rig.touch.meanwhile = { [rig] in
            rig!.touch.meanwhile = nil
            // Straight into the vault, as nobody else can.
            let direct = Direct(engine: RustVault(), handle: rig!.engine.handle.withLock { $0 })
            _ = try direct.call(.delete, .of(.number(session), .bytes(Data(repeating: 1, count: 16)), .bytes(now.id), .bytes(now.revision)))
        }
        await assertThrows(.notGiven, "deleted") { _ = try await self.read("op://Gluon/Example/password") }
        XCTAssertEqual(rig.engine.count(.reveal), 0)
    }

    /// Ctrl-C takes the question away, and nobody gets the answer.
    func testACallerThatLeavesTakesItsQuestionWithIt() async throws {
        _ = try await ready()
        rig.touch.owner = .silent
        let t = rig.transport(as: .cli)
        let (asked, before) = (rig.touch.texts.count, rig.touch.cancelled)
        let waiting = Task { try await self.read("op://Gluon/Example/password", CLIClient(t)) }
        await eventually { rig.touch.texts.count == asked + 1 }
        t.close()
        await assertThrows(.unreachable) { _ = try await waiting.value }
        await eventually { rig.touch.cancelled == before + 1 }
        XCTAssertEqual(rig.engine.count(.reveal), 0)
    }

    func testTheCommandCanAskNothingElse() async throws {
        _ = try await ready()
        let t = rig.transport(as: .cli), session = try await session()
        let ops = rig.engine.ops.withLock { $0.count }
        let numbers = Op.allCases.map(\.rawValue) + AgentOp.allCases.filter { $0 != .hello }.map(\.rawValue) + FillOp.allCases.map(\.rawValue) + [0, 3000, 3003, .max]
        for n in numbers {
            await assertThrows(.notAllowed, "\(n)") { try await self.send(t, n, [.number(session)]) }
        }
        for p in [Program.app, .autofill, .chromeHost] {
            let t = rig.transport(as: p)
            for op in CliOp.allCases { await assertThrows(.notAllowed, "\(p)") { try await self.send(t, op.rawValue, [.text("op://Gluon/Example/password")]) } }
        }
        for op in CliOp.allCases {
            await assertThrows(.badRequest) { try await self.send(t, op.rawValue, [.text("a")], FileHandle(forReadingAtPath: "/dev/null")) }
            for bad in [[], [Value.number(1)], [.text("op://Gluon/Example/password"), .number(1)], Array(repeating: .text("a"), count: 5)] {
                await assertThrows(.notGiven) { try await self.send(t, op.rawValue, bad) }
            }
        }
        XCTAssertEqual(rig.engine.ops.withLock { $0.dropFirst(ops).filter { ![.locate].contains($0) } }, [])
    }
    private func send(_ t: XPCTransport, _ op: UInt32, _ values: [Value], _ file: FileHandle? = nil) async throws {
        try await background {
            var bytes = [UInt8]()
            Value.list(values).write(to: &bytes)
            _ = try t.send(op, bytes, file)
        }
    }

    // MARK: The program

    func testTheWordsOfTheCommand() {
        let request = { CLIClient.Request(rule: "r", method: "GET", target: "/a", headers: $0) }
        for (words, command) in [
            ("read op://Gluon/a/b", CLI.Command.read("op://Gluon/a/b")), ("http r GET /a", .http(request([]), stdin: false, whole: false)),
            ("http r GET /a -i --stdin", .http(request([]), stdin: true, whole: true)),
            ("http r GET /a -H Accept:x:y", .http(request([.init(name: "Accept", value: "x:y")]), stdin: false, whole: false)),
            ("run -- a", .run(files: [], command: ["a"])), ("run --env-file f --env-file g -- a -- --env-file", .run(files: ["f", "g"], command: ["a", "--", "--env-file"])),
            ("run", nil), ("run a", nil), ("run --", nil), ("run --env-file", nil), ("run --env-file f", nil), ("run --env-file f a", nil), ("run -x -- a", nil),
            ("", nil), ("read", nil), ("read a", nil), ("read op://a op://b", nil), ("list", nil), ("http r GET", nil), ("http r GET /a -H", nil), ("http r GET /a -H x", nil),
            ("http r GET /a --other", nil), ("--dir x list", nil),
        ] {
            XCTAssertEqual(CLI.parse(words.split(separator: " ").map(String.init)), command, words)
        }
        XCTAssertEqual(CLI.parse(["http", "r", "GET", "/a", "-H", "Accept:  a b "]), .http(request([.init(name: "Accept", value: "a b")]), stdin: false, whole: false))
    }

    func testTheCommandWritesOnlyTheTextToItsOutput() async throws {
        _ = try await ready()
        let c = CLIClient(rig.transport(as: .cli))
        let ran = try await runCLI(["read", "op://Gluon/Example/password"], c)
        XCTAssertEqual([ran.out, ran.errors], ["dummy-secret\n", ""])
        XCTAssertEqual(ran.code, 0)
        let none = try await runCLI(["read", "op://Gluon/Example/nothing"], c)
        XCTAssertEqual([none.out, none.errors], ["", Failure.notGiven.message + "\n"])
        XCTAssertEqual(none.code, 1)
        let usage = try await runCLI(["list"], c)
        XCTAssertEqual([usage.out, usage.errors], ["", CLI.usage + "\n"])
        XCTAssertEqual(usage.code, 2)
    }

    // MARK: Running a command

    private func run(_ words: [String], _ environment: [String], start: @escaping Running.Start = { Running.start($0, $1, replacing: false) }) async throws -> RanCLI {
        try await runCLI(["run"] + words, CLIClient(rig.transport(as: .cli)), environment: environment.map { Array($0.utf8) }, start: start)
    }

    /// The real start, but next to this program instead of in its place.
    func testACommandGetsTheSecretsAndNothingElseChanges() async throws {
        let m = try await ready()
        let asked = rig.touch.texts.count
        let (env, seen) = (root.appending(path: "a.env"), root.appending(path: "seen"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("# dummy\nPIN='op://Gluon/Example/PIN'\nB=file\n".utf8).write(to: env)
        let ran = try await run(
            ["--env-file", env.path, "--", "sh", "-c", #"printf '%s|' "$A" "$AGAIN" "$PIN" "$B" "$PLAIN" "$1" > "$SEEN"; exit 7"#, "sh", "a b"],
            ["A=op://Gluon/Example/password", "AGAIN=op://Gluon/Example/password", "B=shell", "PLAIN=see op://Gluon/Example/password", "SEEN=\(seen.path)"])
        XCTAssertEqual(ran.code, 7, "the command's own")
        XCTAssertEqual([ran.out, ran.errors], ["", ""])
        XCTAssertEqual(try String(contentsOf: seen, encoding: .utf8), "dummy-secret|dummy-secret|dummy-pin|file|see op://Gluon/Example/password|a b|")
        XCTAssertEqual(rig.touch.texts.count, asked + 2, "once for each reference")
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), [.read, .read])
    }

    func testNothingIsStartedWithoutEverySecret() async throws {
        _ = try await ready()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let started = Counter()
        let start: Running.Start = { _, _ in started.n.withLock { $0 += 1 }; return 0 }
        let none = try await run(["--", "true"], ["A=op://Gluon/Example/password", "B=op://Gluon/Example/nothing"], start: start)
        XCTAssertEqual(none.code, 1)
        XCTAssertTrue(none.errors.hasPrefix(Failure.notGiven.message + "\n") && none.errors.contains("「B」"), none.errors)
        XCTAssertFalse(none.errors.contains("dummy-secret"))
        rig.touch.owner = .no
        let refused = try await run(["--", "true"], ["A=op://Gluon/Example/password"], start: start)
        XCTAssertEqual(refused.code, 1)
        let asked = rig.touch.texts.count, bad = root.appending(path: "bad.env")
        try Data("A=1\nnot a line\n".utf8).write(to: bad)
        for file in [bad.path, root.appending(path: "missing").path] {
            let ran = try await run(["--env-file", file, "--", "true"], ["A=op://Gluon/Example/password"], start: start)
            XCTAssertEqual(ran.code, 2)
        }
        XCTAssertEqual(rig.touch.texts.count, asked, "a file is read before anyone is asked")
        XCTAssertEqual(started.n.withLock { $0 }, 0)
        let plain = try await run(["--", "true"], ["A=1"], start: start)
        XCTAssertEqual(plain.code, 0)
        XCTAssertEqual(started.n.withLock { $0 }, 1)
        let missing = try await run(["--", "/nowhere/at-all"], [])
        XCTAssertEqual(missing.code, 127)
        XCTAssertTrue(missing.errors.contains("/nowhere/at-all"), missing.errors)
    }
    private final class Counter: Sendable { let n = Mutex(0) }

    func testAnEnvFileIsReadInOneWayOnly() throws {
        for (line, value) in [
            ("A=1", "1"), ("export A=1", "1"), ("  A= 1 2  ", "1 2"), ("A=", ""), ("A=''", ""), ("A=a#b", "a#b"), ("A=#b", "#b"), ("A=a # b", "a"), ("A= # b", ""),
            ("A='a # b' # c", "a # b"), ("A=\"a'b\"", "a'b"), ("A='a\\b'", "a\\b"), ("A=$B", "$B"), ("A=b=c", "b=c"), ("\n# x\r\nA=1\r\n", "1"),
        ] {
            let all = try Running.variables(in: line)
            XCTAssertEqual(all.map(\.name), ["A"], line)
            XCTAssertEqual(all.map(\.value), [value], line)
        }
        for line in ["A", "=1", "1A=1", "A B=1", "A =1", "A='1", "A='1'2", "A='1'#2", "A=\"a\\nb\"", "A=a\0b", "A-B=1"] {
            XCTAssertThrowsError(try Running.variables(in: "B=1\n" + line), line) { XCTAssertEqual($0 as? Running.BadLine, .init(number: 2), line) }
        }
    }

    func testWhatIsNotChangedArrivesAsItWas() throws {
        let odd: [[UInt8]] = [Array("A=1".utf8), [0x42, 0x3d, 0xff, 0xfe], Array("noequals".utf8), Array("A=2".utf8), Array("E=".utf8)]
        XCTAssertEqual(try Running.environment(odd, []) { _ in "" }, odd)
        let changed = try Running.environment(odd, [("A", "3"), ("A", "4")]) { _ in "" }
        XCTAssertEqual(changed, [odd[1], odd[2], odd[4], Array("A=4".utf8)])
        XCTAssertThrowsError(try Running.environment([Array("A=op://x".utf8)], []) { _ in "a\0b" })
        XCTAssertTrue(Running.current.contains { $0.starts(with: Array("PATH=".utf8)) })
    }
}

struct RanCLI: Sendable {
    let code: Int32
    let out: String
    let errors: String
}
@MainActor func runCLI(_ words: [String], input: Data = Data(), _ c: CLIClient, environment: [[UInt8]] = [], start: @escaping Running.Start = { _, _ in 0 }) async throws -> RanCLI {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let files = ["in", "out", "err"].map { folder.appending(path: $0) }
    for f in files { try input.write(to: f) }
    let handles = [try FileHandle(forReadingFrom: files[0])] + (try files.dropFirst().map {
        try Data().write(to: $0)
        return try FileHandle(forWritingTo: $0)
    })
    let code = try await background { CLI.run(words, input: handles[0], output: handles[1], errors: handles[2], c, environment: environment, start: start) }
    return RanCLI(code: code, out: String(decoding: try Data(contentsOf: files[1]), as: UTF8.self), errors: String(decoding: try Data(contentsOf: files[2]), as: UTF8.self))
}

/// Rules for requests: the shipped courier, over real TLS, to a server of our own.
@MainActor final class HTTPTests: RigCase {
    private static let host = "api.example.test", secret = "dummy-x7Kq2mVt9Rb/1+2"
    private var server: TLSServer!
    private var client: CLIClient!

    override func setUp() async throws {
        try await super.setUp()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        server?.stop()
        (server, client) = (nil, nil)
        try await super.tearDown()
    }

    private func rule(_ name: String = "api", perHour: Int = 100, _ change: (inout Rule.Http) -> Void = { _ in }) -> Rule {
        var h = Rule.Http(host: Self.host, methods: Set(Rule.Http.Method.allCases), path: "/v1/*", maxBody: 1024 * 1024)
        change(&h)
        return Rule(name: name, perHour: perHour, allows: .http(h))
    }
    /// The server shows a certificate for `name`, and the agent trusts that very one if `trusted`.
    private func ready(_ rules: [Rule]? = nil, limit: Double = 20, name: String = host, expired: Bool = false, trusted: Bool = true, resuming: Bool = false) async throws -> AppModel {
        let who = try DummyIdentity(for: name, in: root, expired: expired)
        server = try await TLSServer(who, resuming: resuming)
        let m = try await opened(courier: Courier(limit: limit, anchors: trusted ? [who.certificate] : [], server.way))
        try await m.add(.token, login("Example", secret: Self.secret), request: UUID())
        for r in rules ?? [rule()] { try await m.allow(r, for: m.items[0]) }
        client = CLIClient(rig.transport(as: .cli))
        return m
    }
    @discardableResult private func ask(
        _ target: String = "/v1/a", _ method: String = "GET", rule: String = "api", headers: [String: String] = [:], body: Data = Data()
    ) async throws -> CLIClient.Response {
        let r = CLIClient.Request(rule: rule, method: method, target: target, headers: headers.map { .init(name: $0, value: $1) }, body: body)
        return try await background { [client] in try client!.http(r) }
    }
    private func results(_ m: AppModel) async throws -> [Use.Result] {
        try await m.refreshActivity()
        return m.activity.map(\.result)
    }

    func testTheServerGetsTheSecretAndTheCallerOnlyTheAnswer() async throws {
        let m = try await ready()
        let asked = rig.touch.texts.count
        server.answers("201 Created", ["X-One: 1"], body: "{\"id\":1}")
        let a = try await ask("/v1/a%20b/?q=%2F..%2F&x", headers: ["Accept": "a/b"])
        XCTAssertEqual([a.status, a.body.count], [201, 8])
        XCTAssertEqual(a.headers.filter { $0.name == "X-One" }.map(\.value), ["1"])
        let r = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(r.head[0], "GET /v1/a%20b/?q=%2F..%2F&x HTTP/1.1")
        for (name, value) in [("Host", Self.host), ("Authorization", "Bearer \(Self.secret)"), ("Accept", "a/b"), ("Accept-Encoding", "identity"), ("User-Agent", "Gluon")] {
            XCTAssertEqual(r.header(name), [value], name)
        }
        XCTAssertEqual(server.places, ["CONNECT \(Self.host):443 HTTP/1.1"])
        XCTAssertEqual(rig.touch.texts.count, asked, "the rule was the answer")
        let done = try await results(m)
        XCTAssertEqual(done, [.sent])
        XCTAssertEqual(m.activity[0].rule, "api")
        XCTAssertEqual(m.activity[0].about, "「Example」")
        XCTAssertEqual(m.activity[0].process, Int(getpid()))
    }

    func testWhatIsSentIsLetterByLetterWhatWasAllowed() async throws {
        _ = try await ready([rule { $0.path = "/*" }])
        let targets = [
            "/", "/?", "/a/", "/a?", "/a?b=/../c", "/a?%2E%2E%2F", "/a%20b", "/%E3%81%82", "/%e3%81%82", "/a:b@c", "/a,b=c+d!$&'()*~", "/.a", "/a..", "/...a", "/a?x=[y",
            "/a%5B1%5D", "/a?b=c+d%2B&&=", "/a?http://other.test/",
        ]
        var sent = [String]()
        for t in targets {
            do {
                try await ask(t)
                sent.append(t)
            } catch { XCTAssertEqual(error as? Failure, .notGiven, t) }
        }
        XCTAssertEqual(server.requests.map { $0.head[0] }, sent.map { "GET \($0) HTTP/1.1" })
        XCTAssertEqual(targets.filter { !sent.contains($0) }, ["/a?x=[y"])
        for bad in ["https://a.test/a b", "https://a.test/あ", "https://a.test/a|b"] {
            XCTAssertThrowsError(try Courier.Parcel(.list([.text(bad), .list([]), .list([])]), method: "GET", body: Data()), "never repaired")
        }
    }

    func testBodiesMethodsAndTheOtherWaysToShowTheSecret() async throws {
        _ = try await ready([rule(), rule("basic") { ($0.path, $0.auth) = ("/b", .basic) }, rule("key") { ($0.path, $0.auth, $0.port) = ("/k", .header("X-Api-Key"), 8443) }])
        let body = Data((0..<1024 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        for method in ["POST", "PUT", "PATCH", "DELETE"] {
            try await ask("/v1/a", method, body: body)
            let r = try XCTUnwrap(server.requests.last)
            XCTAssertEqual(r.head[0], "\(method) /v1/a HTTP/1.1")
            XCTAssertEqual(r.body, body)
            XCTAssertEqual(r.header("Content-Type"), ["application/octet-stream"])
        }
        try await ask("/v1/a", "POST", headers: ["content-type": "application/json"], body: Data("{}".utf8))
        XCTAssertEqual(server.requests.last?.header("Content-Type"), ["application/json"])
        try await ask("/b", rule: "basic")
        XCTAssertEqual(server.requests.last?.header("Authorization"), ["Basic " + Data("me:\(Self.secret)".utf8).base64EncodedString()])
        try await ask("/k", rule: "key")
        XCTAssertEqual(server.requests.last?.header("X-Api-Key"), [Self.secret])
        XCTAssertEqual(server.requests.last?.header("Authorization"), [])
        XCTAssertEqual(server.requests.last?.header("Host"), ["\(Self.host):8443"])
        server.answers("200 OK", body: "")
        let head = try await ask("/v1/a", "HEAD")
        XCTAssertEqual([head.status, head.body.count], [200, 0])
    }

    func testWhatNoRuleAllowsReachesNobody() async throws {
        let m = try await ready([rule { ($0.methods, $0.maxBody) = ([.get, .post], 4) }])
        let refused: [(String, String, String, [String: String], Int)] = [
            ("/v2", "GET", "api", [:], 0), ("/v1/../v2", "GET", "api", [:], 0), ("/v1/%2e%2e/v2", "GET", "api", [:], 0), ("/v1/a", "DELETE", "api", [:], 0),
            ("/v1/a", "POST", "api", [:], 5), ("/v1/a", "GET", "api", [:], 1), ("/v1/a", "GET", "other", [:], 0), ("https://evil.test/v1/a", "GET", "api", [:], 0),
            ("/v1/a", "GET", "api", ["Host": "evil.test"], 0), ("/v1/a", "GET", "api", ["Authorization": "x"], 0), ("/v1/a", "GET", "api", ["Cookie": "x"], 0),
            ("/v1/a", "GET", "api", ["Proxy-Authorization": "x"], 0), ("/v1/a", "GET", "api", ["Accept": "x\r\nHost: evil.test"], 0),
        ]
        for (target, method, name, headers, size) in refused {
            await assertThrows(.notGiven, "\(method) \(target) \(headers)") { try await self.ask(target, method, rule: name, headers: headers, body: Data(count: size)) }
        }
        let before = try await results(m)
        XCTAssertEqual(before, refused.reversed().map { $0.2 == "api" ? .notInRule : .noRule })
        try await m.remove(m.items[0].rules[0], from: m.items[0])
        await assertThrows(.notGiven, "removed") { try await self.ask() }
        rig.agent.lock()
        await eventually { m.phase == .locked }
        let asked = rig.touch.texts.count
        await assertThrows(.notGiven, "locked") { try await self.ask() }
        XCTAssertEqual(rig.touch.texts.count, asked)
        try await m.unlock(.password(password))
        let after = try await results(m)
        XCTAssertEqual(Array(after.prefix(2)), [.locked, .noRule])
        XCTAssertEqual(server.places, [])
    }

    func testUsesAreCountedByTheHour() async throws {
        let m = try await ready([rule(perHour: 2)])
        for _ in 0..<2 { try await ask() }
        await assertThrows(.notGiven) { try await self.ask() }
        rig.clock.advance(.seconds(3599))
        await assertThrows(.notGiven) { try await self.ask() }
        rig.clock.advance(.seconds(1))
        try await ask()
        let all = try await results(m)
        XCTAssertEqual(all, [.sent, .tooMany, .tooMany, .sent, .sent])
        XCTAssertEqual(server.requests.count, 3)
    }

    // MARK: What the owner is asked

    func testTheOwnerSeesTheWholeRule() async throws {
        let m = try await ready([rule(perHour: 7) { ($0.port, $0.methods, $0.auth, $0.maxBody) = (8443, [.post, .get], .header("X-Api-Key"), 300) }])
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「Example」（ユーザー名「me」）のルール「api」を保存し、どのプログラムからでも、「https://api.example.test:8443/v1/*」（その下のすべてのパス）へのGET・POSTを、秘密の値を「X-Api-Key」ヘッダーとして付けて送ること（本文は300バイトまで）を、30日間、確認なしで1時間に7回まで許可")
        guard case .http(let h) = m.items[0].rules[0].allows else { return XCTFail() }
        XCTAssertEqual(h, Rule.Http(host: Self.host, port: 8443, methods: [.get, .post], path: "/v1/*", auth: .header("X-Api-Key"), maxBody: 300))
        let long = String(repeating: "a", count: 40) + "." + String(repeating: "b", count: 40) + ".test"
        for (auth, shown) in [(Rule.Http.Auth.bearer, "秘密の値をBearerトークンとして"), (.basic, "ユーザー名と秘密の値をBasic認証として")] {
            try await m.allow(rule("long \(shown.count)") { ($0.host, $0.path, $0.auth) = (long, "/" + String(repeating: "c", count: 99), auth) }, for: m.items[0])
            let text = try XCTUnwrap(rig.touch.texts.last)
            XCTAssertTrue(text.contains("「https://\(long)/\(String(repeating: "c", count: 99))」へのGET・HEAD・POST・PUT・PATCH・DELETEを、\(shown)付けて"), text)
        }
    }

    func testWhatCannotBeSavedIsNotAsked() async throws {
        let m = try await ready()
        let asked = rig.touch.texts.count
        for change: (inout Rule.Http) -> Void in [
            { $0.host = "localhost" }, { $0.host = "127.0.0.1" }, { $0.host = "a.test/x" }, { $0.path = "/a/../*" }, { $0.path = "/a*" }, { $0.methods = [] }, { $0.port = 0 }, { $0.port = 70000 },
            { $0.auth = .header("Host") }, { $0.maxBody = 1024 * 1024 + 1 },
        ] {
            await assertThrows(.badRule) { try await m.allow(self.rule("new", change), for: m.items[0]) }
        }
        try await m.add(.note, login("Note"), request: UUID())
        let note = try XCTUnwrap(m.items.first { $0.kind == .note })
        await assertThrows(.badCredential) { try await m.allow(self.rule("new"), for: note) }
        XCTAssertEqual(rig.touch.texts.count, asked)
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.allow(self.rule("new"), for: m.items.first { $0.kind == .token }!) }
        await assertThrows(.notGiven) { try await self.ask(rule: "new") }
        XCTAssertEqual(server.places, [])
    }

    /// Whoever may send could also try many guesses at once, if the server repeats them in its answer.
    func testASecretThatCanBeGuessedGetsNoRule() async throws {
        let m = try await ready()
        try await m.add(.login, login("Weak", secret: "83920174"), request: UUID())
        await assertThrows(.badCredential) { try await m.allow(self.rule("weak") { $0.auth = .basic }, for: m.items.first { $0.title == "Weak" }!) }
        XCTAssertEqual(m.items.first { $0.title == "Weak" }?.rules, [])
    }

    // MARK: How often it is sent

    /// macOS repeats a request by itself if the server hangs up.
    func testARequestWithoutAnAnswerIsNotSentAgain() async throws { try await sentOnce(resuming: false) }
    func testARequestWithoutAnAnswerIsNotSentAgainOverTheSameEncryption() async throws { try await sentOnce(resuming: true) }
    private func sentOnce(resuming: Bool) async throws {
        let m = try await ready([rule(perHour: 1000)], resuming: resuming)
        server.answers { _, c in c.cancel() }
        for method in ["HEAD", "POST", "PUT", "PATCH", "DELETE"] {
            for body in ["", "body"] where method != "HEAD" || body.isEmpty {
                let before = server.requests.count
                await assertThrows(.noAnswer, method) { try await self.ask("/v1/a", method, body: Data(body.utf8)) }
                XCTAssertEqual(server.requests.count, before + 1, method)
                XCTAssertEqual(server.requests.last?.body, Data(body.utf8))
            }
        }
        try await m.refreshActivity()
        XCTAssertTrue(m.activity.allSatisfy { $0.result == .noAnswer })
    }

    /// Nothing stops macOS from repeating a GET in every case, so each time counts as a use.
    func testAGetIsNotSentAgainOverANewConnection() async throws { try await everySendCounts(most: 1, resuming: false) }
    func testEveryTimeAGetIsSentCounts() async throws { try await everySendCounts(most: 2, resuming: true) }
    private func everySendCounts(most: Int, resuming: Bool) async throws {
        _ = try await ready([rule(perHour: 12)], resuming: resuming)
        server.answers { _, c in c.cancel() }
        var tries = 0
        while tries < 20 {
            let before = server.requests.count
            do { try await ask() } catch Failure.notGiven { break } catch { XCTAssertEqual(error as? Failure, .noAnswer) }
            tries += 1
            XCTAssertLessThanOrEqual(server.requests.count - before, most)
        }
        XCTAssertGreaterThan(tries, 4)
        XCTAssertTrue((12...13).contains(server.requests.count), "\(server.requests.count) in \(tries) tries")
    }

    /// Old kinds of TLS can be broken by whoever is on the way.
    func testOldEncryptionIsNotSpoken() {
        XCTAssertEqual(Courier().configuration.tlsMinimumSupportedProtocolVersion, .TLSv12)
    }

    // MARK: Answers

    /// The server decides how long that takes, so it must hold up neither the owner nor a lock.
    func testTheSearchOfAnAnswerHoldsUpNothing() async throws {
        let m = try await ready()
        let hold = Hold(rig, .httpCheck)
        let waiting = Task { try await self.ask() }
        await fulfillment(of: [hold.reached], timeout: 10)
        try await m.add(.note, login("Meanwhile"), request: UUID())
        XCTAssertEqual(m.items.count, 2)
        rig.agent.lock()
        await eventually { self.rig.engine.done.withLock { $0.last } == .lock }
        hold.release()
        await assertThrows(.noAnswer) { _ = try await waiting.value }
    }

    func testAnAnswerWithTheSecretInItIsKeptBack() async throws {
        let m = try await ready([rule(), rule("basic") { $0.auth = .basic }])
        let s = Data(Self.secret.utf8), basic = Data("me:\(Self.secret)".utf8).base64EncodedString()
        let forms = [
            Self.secret, s.base64EncodedString(), Data("x\(Self.secret)".utf8).base64EncodedString(), s.map { String(format: "%02x", $0) }.joined(), s.map { String(format: "%02X", $0) }.joined(),
            "dummy-x7Kq2mVt9Rb%2F1%2B2", "dummy-x7Kq2mVt9Rb%2f1%2b2", "dummy-x7Kq2mVt9Rb\\/1+2",
        ]
        for f in forms {
            server.answers("200 OK", body: "{\"you sent\":\"\(f)\"}")
            await assertThrows(.answerWithheld, f) { try await self.ask() }
            server.answers("302 Found", ["Location: https://a.test/?t=\(f)"])
            await assertThrows(.answerWithheld, "\(f) in a header") { try await self.ask() }
        }
        server.answers("200 OK", body: "Basic \(basic)")
        await assertThrows(.answerWithheld) { try await self.ask(rule: "basic") }
        // Packed, so nobody can look into it.
        server.answers("200 OK", ["Content-Encoding: gzip"], body: "x")
        await assertThrows(.answerWithheld) { try await self.ask() }
        let all = try await results(m)
        XCTAssertEqual(all, Array(repeating: .withheld, count: forms.count * 2 + 2))
        server.answers("200 OK", body: "dummy-x7Kq2mVt9Rb/1 2")
        try await ask()
    }

    func testARedirectIsAnAnswerAndIsNotFollowed() async throws {
        _ = try await ready()
        for status in ["301 Moved Permanently", "302 Found", "303 See Other", "307 Temporary Redirect", "308 Permanent Redirect"] {
            for to in ["/v1/b", "https://evil.test/v1/a"] {
                let before = server.requests.count
                server.answers(status, ["Location: \(to)"])
                let a = try await ask("/v1/a", "POST", body: Data("x".utf8))
                XCTAssertEqual(String(a.status), String(status.prefix(3)))
                XCTAssertEqual(a.headers.first { $0.name == "Location" }?.value, to)
                XCTAssertEqual(server.requests.count, before + 1)
            }
        }
        XCTAssertEqual(Set(server.places), ["CONNECT \(Self.host):443 HTTP/1.1"])
    }

    func testCookiesAndCachesDoNotExist() async throws {
        _ = try await ready()
        server.answers("200 OK", ["Set-Cookie: session=1; Path=/", "Cache-Control: max-age=3600", "ETag: \"1\""], body: "one")
        for n in 1...2 {
            let a = try await ask()
            XCTAssertEqual(a.headers.filter { $0.name.lowercased().contains("cookie") }, [], "it would let the caller in without us")
            XCTAssertEqual(server.requests.count, n)
        }
        XCTAssertTrue(server.requests.allSatisfy { $0.header("Cookie").isEmpty && $0.header("If-None-Match").isEmpty })
        let c = Courier().configuration
        XCTAssertTrue(c.httpCookieStorage == nil && c.urlCache == nil && c.urlCredentialStorage == nil && !c.httpShouldSetCookies)
        XCTAssertEqual(c.connectionProxyDictionary?.count, 0, "nil would mean the proxies of this Mac")
        XCTAssertEqual(c.proxyConfigurations.count, 0)
        // Also in deed: here is a proxy that would work, and it is left alone.
        let places = server.places.count, way = server.way
        let direct = Courier(limit: 5) {
            let shipped = $0.connectionProxyDictionary
            way($0)
            $0.connectionProxyDictionary = shipped
        }
        let parcel = try Courier.Parcel(.list([.text("https://\(Self.host)/"), .list([]), .list([])]), method: "GET", body: Data())
        let trip = await direct.send(parcel)
        XCTAssertThrowsError(try trip.result.get(), "nobody has that name") {
            XCTAssertTrue([.cannotFindHost, .notConnectedToInternet].contains(($0 as? URLError)?.code)) // the second without a network
        }
        XCTAssertEqual(trip.sent, 0)
        XCTAssertEqual(server.places.count, places)
    }

    func testAServerThatWantsAnotherPasswordGetsNone() async throws {
        _ = try await ready()
        for kind in ["Basic realm=\"x\"", "Negotiate", "NTLM", "Digest realm=\"x\", nonce=\"1\""] {
            let before = server.requests.count
            server.answers("401 Unauthorized", ["WWW-Authenticate: \(kind)"], body: "no")
            let a = try await ask()
            XCTAssertEqual(a.status, 401)
            XCTAssertEqual(a.headers.first { $0.name.lowercased() == "www-authenticate" }?.value, kind)
            XCTAssertEqual(server.requests.count, before + 1, "\(kind) \(server.requests.suffix(2).map(\.head))")
        }
    }

    func testAnAnswerHasALargestSize() async throws {
        let m = try await ready()
        let most = Courier.answerMax
        for (size, chunked) in [(most, false), (most + 1, false), (most + 1, true)] {
            server.answers { _, c in
                let head = "HTTP/1.1 200 OK\r\nConnection: close\r\n" + (chunked ? "Transfer-Encoding: chunked\r\n\r\n\(String(size, radix: 16))\r\n" : "Content-Length: \(size)\r\n\r\n")
                c.send(content: Data(head.utf8) + Data(count: size) + Data((chunked ? "\r\n0\r\n\r\n" : "").utf8), isComplete: true, completion: .contentProcessed { _ in })
            }
            if size == most {
                let a = try await ask()
                XCTAssertEqual(a.body, Data(count: most))
            } else {
                await assertThrows(.noAnswer) { try await self.ask() }
            }
        }
        let all = try await results(m)
        XCTAssertEqual(all, [.noAnswer, .noAnswer, .sent])
    }

    /// Also one that always sends a little more, so that it never seems to stand still.
    func testAnAnswerHasALongestTime() async throws {
        _ = try await ready(limit: 1)
        let slowly: TLSServer.Act = { _, c in
            c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            @Sendable func more(_ n: Int) {
                guard n > 0 else { return }
                c.send(content: Data("x".utf8), completion: .contentProcessed { _ in })
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { more(n - 1) }
            }
            more(100)
        }
        let never: TLSServer.Act = { _, _ in }
        for act in [never, slowly] {
            server.answers(act)
            let start = ContinuousClock.now
            await assertThrows(.noAnswer) { try await self.ask() }
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(8))
        }
        XCTAssertEqual(server.requests.count, 2)
    }

    // MARK: Who the server is

    /// Whatever address a name leads to, only its owner has the certificate. So a name that was made to lead
    /// into the owner's own network gets nothing.
    func testAServerWithoutTheRightCertificateHearsNothing() async throws {
        for (name, expired, trusted) in [("other.example.test", false, true), (Self.host, true, true), (Self.host, false, false)] {
            _ = try await ready(name: name, expired: expired, trusted: trusted)
            await assertThrows(.noAnswer, "\(name) \(expired) \(trusted)") { try await self.ask() }
            XCTAssertEqual(server.places.isEmpty, false, "it was tried")
            XCTAssertEqual(server.requests, [])
            server.stop()
            rig.engine.end()
            rig = nil
            try FileManager.default.removeItem(at: root)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
    }

    // MARK: Ending early

    func testALockEndsWhatIsOnItsWay() async throws {
        let m = try await ready()
        server.answers { _, _ in }
        let waiting = Task { try await self.ask() }
        await eventually { server.requests.count == 1 }
        rig.agent.lock()
        let start = ContinuousClock.now
        await assertThrows(.noAnswer) { _ = try await waiting.value }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        await eventually { m.phase == .locked }
        // A lock just before it leaves, and one while the answer is being searched.
        for (op, sent) in [(Op.httpPrepare, 0), (.httpCheck, 1)] {
            try await m.unlock(.password(password))
            server.answers("200 OK", body: "late")
            let before = server.places.count, hold = Hold(rig, op)
            let waiting = Task { try await self.ask() }
            await fulfillment(of: [hold.reached], timeout: 10)
            rig.agent.lock()
            hold.release()
            do {
                _ = try await waiting.value
                XCTFail("answered after a lock")
            } catch { XCTAssertTrue([.notGiven, .noAnswer].contains(error as? Failure)) }
            XCTAssertEqual(server.places.count, before + sent, "\(op)")
            await eventually { m.phase == .locked }
        }
        try await m.unlock(.password(password))
        try await ask()
    }

    /// A program that works all night does not keep the vault open.
    func testARequestDoesNotCountAsTheOwnerBeingThere() async throws {
        let m = try await ready()
        for i in 0..<(8 * 60 * 2) {
            rig.agent.check()
            if i % 60 == 0 { try await ask() }
            rig.clock.advance(.seconds(30))
        }
        rig.agent.check()
        await assertThrows(.notGiven) { try await self.ask() }
        await eventually { m.phase == .locked }
    }

    func testACallerThatLeavesEndsItsRequest() async throws {
        let m = try await ready()
        let ended = XCTestExpectation()
        server.answers { _, c in c.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, end, error in if end || error != nil { ended.fulfill() } } }
        let t = rig.transport(as: .cli)
        client = CLIClient(t)
        let waiting = Task { try await self.ask() }
        await eventually { server.requests.count == 1 }
        t.close()
        await assertThrows(.unreachable) { _ = try await waiting.value }
        await fulfillment(of: [ended], timeout: 5)
        // Also if it leaves before anything was sent.
        let next = rig.transport(as: .cli), hold = Hold(rig, .httpPrepare), before = server.places.count
        client = CLIClient(next)
        let late = Task { try await self.ask() }
        await fulfillment(of: [hold.reached], timeout: 10)
        next.close()
        await assertThrows(.unreachable) { _ = try await late.value }
        try await Task.sleep(for: .milliseconds(200)) // for the agent to hear of it
        hold.release()
        var all = [Use.Result]()
        for _ in 0..<100 where all.count < 2 {
            all = try await results(m)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(all, [.noAnswer, .noAnswer])
        XCTAssertEqual(server.places.count, before)
    }

    func testOnlySoManyAreOnTheirWayAtOnce() async throws {
        _ = try await ready([rule(perHour: Agent.sendingMax + 1)])
        server.answers { _, _ in }
        let waiting = (0..<Agent.sendingMax).map { _ in Task { try await self.ask() } }
        await eventually { server.requests.count == Agent.sendingMax }
        await assertThrows(.notGiven) { try await self.ask() }
        XCTAssertEqual(rig.engine.count(.httpPrepare), Agent.sendingMax, "and it was not counted")
        server.stop()
        for w in waiting { await assertThrows(.noAnswer) { _ = try await w.value } }
    }

    /// Refusals could be made without end. They must not push out what really left.
    func testWhatWasSentStaysInTheList() async throws {
        let m = try await ready()
        try await ask()
        for _ in 0..<201 { await assertThrows(.notGiven) { try await self.ask("/v2") } }
        let all = try await results(m)
        XCTAssertEqual(all.count, 200)
        XCTAssertEqual(all.last, .sent)
    }

    func testTheCommandPassesOnTheAnswer() async throws {
        _ = try await ready()
        server.answers("200 OK", ["X-One: 1"], body: "{}")
        let ran = try await runCLI(["http", "api", "POST", "/v1/a", "--stdin"], input: Data("body".utf8), client)
        XCTAssertEqual([ran.out, ran.errors], ["{}", ""])
        XCTAssertEqual(ran.code, 0)
        XCTAssertEqual(server.requests.last?.body, Data("body".utf8))
        server.answers("404 Not Found", ["X-One: 1"], body: "no")
        let whole = try await runCLI(["http", "api", "GET", "/v1/a", "-i"], client)
        XCTAssertTrue(whole.out.hasPrefix("404\n") && whole.out.contains("X-One: 1\n") && whole.out.hasSuffix("\n\nno"), whole.out)
        XCTAssertEqual(whole.code, 3)
        let before = server.requests.count
        let big = try await runCLI(["http", "api", "POST", "/v1/a", "--stdin"], input: Data(count: CLI.bodyMax + 1), client)
        XCTAssertEqual(big.code, 2)
        XCTAssertEqual(server.requests.count, before)
    }
}
