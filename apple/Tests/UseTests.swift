import AppKit
import SwiftUI
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// What the window says of rules, references and passkeys, against what the agent and the shell really do.
@MainActor final class UseTests: RigCase {
    private let token = "dummy-Zx7Kq2mVt9RbZ4wLsP3n"
    private func item(_ m: AppModel, _ title: String) throws -> Item { try XCTUnwrap(m.items.first { $0.title == title }) }
    private func run(_ words: [String], home: URL, in folder: URL? = nil) throws -> (status: Int32, text: String) {
        let (p, out) = (Process(), Pipe())
        (p.executableURL, p.arguments) = (URL(filePath: words[0]), Array(words.dropFirst()))
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
        p.currentDirectoryURL = folder ?? home
        (p.standardOutput, p.standardError, p.standardInput) = (out, out, FileHandle.nullDevice)
        try p.run()
        let text = String(decoding: try out.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, text)
    }

    // MARK: The form of a rule

    /// The form may miss something, which the agent then refuses. It must never refuse what the agent takes.
    func testTheFormAndTheVaultAgree() async throws {
        let m = try await opened()
        try await m.add(.token, login("Token", secret: token), request: UUID())
        try await m.add(.login, login("Colon", secret: token), request: UUID())
        typealias Change = (inout RuleDraft) -> Void
        let good: [(String, Change)] = [
            ("usual", { _ in }), ("host", { $0.host = " API_1.Example.test\n" }), ("all below", { $0.path = "/*" }), ("below", { $0.path = "/v1/*" }), ("end", { $0.path = "/v1/" }),
            ("escaped", { $0.path = "/a%20b/~x" }), ("ports", { $0.port = "８４４３" }), ("port", { $0.port = "65535" }), ("most", { $0.perHour = "1000" }), ("one", { $0.perHour = "１" }),
            ("header", { ($0.how, $0.header) = (.header, "X-Api_Key") }), ("no body", { $0.body = 0 }), ("large", { $0.body = 1024 * 1024 }), ("name", { $0.name = String(repeating: "名", count: 60) }),
            ("methods", { $0.methods = Set(Rule.Http.Method.allCases) }), ("long path", { $0.path = "/" + String(repeating: "a", count: 99) }), ("basic", { $0.how = .basic }), ("dots", { $0.path = "/a..b/.c" }),
        ]
        var bad: [(RuleDraft.Field, Change)] = [
            (.name, { $0.name = " " }), (.name, { $0.name = String(repeating: "a", count: 61) }), (.name, { $0.name = "a\u{7}b" }),
            (.host, { $0.host = "" }), (.host, { $0.host = "localhost" }), (.host, { $0.host = "a.localhost" }), (.host, { $0.host = "127.0.0.1" }), (.host, { $0.host = "example" }), (.host, { $0.host = "a..test" }),
            (.host, { $0.host = "a.test." }), (.host, { $0.host = "https://a.test/x" }), (.host, { $0.host = "a.test:80" }), (.host, { $0.host = "例え.test" }), (.host, { $0.host = String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 41) }),
            (.path, { $0.path = "" }), (.path, { $0.path = "v1" }), (.path, { $0.path = "/a?b" }), (.path, { $0.path = "/a#b" }), (.path, { $0.path = "/a*" }), (.path, { $0.path = "/*/a" }), (.path, { $0.path = "/a//b" }), (.path, { $0.path = "/a//*" }),
            (.path, { $0.path = "/a/../b" }), (.path, { $0.path = "/./a" }), (.path, { $0.path = "/a b" }), (.path, { $0.path = "/a;b" }), (.path, { $0.path = "/日本" }), (.path, { $0.path = "/a\\b" }), (.path, { $0.path = "/" + String(repeating: "a", count: 100) }),
            (.methods, { $0.methods = [] }), (.port, { $0.port = "0" }), (.port, { $0.port = "65536" }), (.perHour, { $0.perHour = "0" }), (.perHour, { $0.perHour = "1001" }), (.body, { $0.body = 1024 * 1024 + 1 }),
        ]
        // Apart from the list above: together they take the compiler too long on a slow Mac.
        let headers: [String] = ["", "Host", "cookie", "Content-Type", "Accept", "If-Match", "Proxy-X", "User-Agent", "X-Api-Version", "Idempotency-Key", "a b", "é", String(repeating: "x", count: 41)]
        for h in headers { bad.append((.header, { ($0.how, $0.header) = (.header, h) })) }
        for (name, change) in good {
            let i = try item(m, "Token")
            var d = RuleDraft(for: i, among: m.items)
            (d.name, d.host, d.path) = ("r", "api.example.test", "/v1/me")
            change(&d)
            XCTAssertEqual(d.problems, [], name)
            try await m.allow(try XCTUnwrap(d.rule, name), for: i)
            let saved = try XCTUnwrap(item(m, "Token").rules.first, name)
            // Opened again it is the same rule, and nothing has changed by looking.
            XCTAssertEqual(RuleDraft(for: try item(m, "Token"), among: m.items, changing: saved).rule, saved, name)
            await m.stopAsked(saved, of: try item(m, "Token"))
            XCTAssertEqual(try item(m, "Token").rules, [], name)
        }
        for (n, (field, change)) in bad.enumerated() {
            let i = try item(m, "Token")
            var d = RuleDraft(for: i, among: m.items)
            (d.name, d.host, d.path) = ("r", "api.example.test", "/v1/me")
            change(&d)
            XCTAssertEqual(d.problems, [field], "\(n)")
            XCTAssertNil(d.rule)
            // What the vault says of the same thing.
            let port = Int(d.port) ?? -1, auth: Rule.Http.Auth = d.how == .header ? .header(d.header) : .bearer
            let rule = Rule(name: d.name, perHour: Int(d.perHour) ?? -1, allows: .http(.init(host: d.host, port: port, methods: d.methods, path: d.path, auth: auth, maxBody: d.body)))
            await assertThrows(.badRule, "\(field) \(n)") { try await m.allow(rule, for: i) }
        }
        XCTAssertEqual(rig.touch.texts.count { $0.contains("ルール") }, good.count, "nobody was asked about a bad one")
    }

    func testAProposalIsNarrowAndFits() async throws {
        let m = try await opened()
        try await m.add(.token, login("Site", secret: token, site: "https://api.example.test/v1"), request: UUID())
        try await m.add(.login, login("Port", secret: token, site: "http://localhost:8080"), request: UUID())
        var d = RuleDraft(for: try item(m, "Site"), among: m.items)
        XCTAssertEqual([d.host, d.path, d.port, d.perHour], ["api.example.test", "", "443", "120"])
        XCTAssertEqual(d.methods, [.get])
        XCTAssertFalse(d.isComplete, "the owner names it and says which path")
        (d.name, d.path) = ("status", "/v1/me")
        XCTAssertTrue(d.isComplete)
        try await m.allow(try XCTUnwrap(d.rule), for: item(m, "Site"))
        d = RuleDraft(for: try item(m, "Port"), among: m.items)
        XCTAssertEqual(d.host, "")
        XCTAssertEqual(d.how, .basic, "a login has a user name")
        d.name = "status"
        XCTAssertNotNil(d.problem(.name), "vlt would not know which one is meant")
        let saved = try XCTUnwrap(item(m, "Site").rules.first)
        XCTAssertNil(RuleDraft(for: try item(m, "Site"), among: m.items, changing: saved).problem(.name), "its own name")
    }

    func testWideLettersMeanTheSame() async throws {
        let m = try await opened()
        try await m.add(.token, login("Token", secret: token), request: UUID())
        var d = RuleDraft(for: try item(m, "Token"), among: m.items)
        (d.name, d.host, d.path, d.how, d.header, d.port) = ("r", "ａｐｉ．Example．test", "／v1／ｍe", .header, "Ｘ-Key", "８443 ")
        XCTAssertEqual(d.problems, [])
        XCTAssertEqual(d.rule?.http, .init(host: "api.example.test", port: 8443, path: "/v1/me", auth: .header("X-Key")))
        for f in RuleDraft.Field.allCases { d.tidy(f) }
        XCTAssertEqual([d.host, d.path, d.header, d.port], ["api.example.test", "/v1/me", "X-Key", "8443"], "the owner sees what is saved")
        d.path = "ｖ1"
        d.tidy(.path)
        XCTAssertEqual(d.path, "ｖ1", "a slip stays as it was typed")
        XCTAssertEqual(d.problem(.path), "「/」で始めてください")
    }

    // MARK: What is said of a rule

    /// The owner decides by this whether to stop it.
    func testAllOfASavedRuleIsSaid() {
        func said(_ r: Rule) -> [String] { r.facts.map { "\($0): \($1)" } }
        XCTAssertEqual(said(Rule(name: "r", perHour: 7, allows: .http(.init(host: "api.example.test", port: 8443, methods: [.delete, .post], path: "/v1/*", auth: .header("X-Key"), maxBody: 16 * 1024)))), [
            "できること: POST、DELETEを送る", "送り先: https://api.example.test:8443/v1/*（この下の全部）", "秘密: ヘッダー「X-Key」に入れて送る", "本文: 16KBまで", "回数: 1時間に7回まで",
        ])
        XCTAssertEqual(said(Rule(name: "r", allows: .http(.init(host: "api.example.test", path: "/v1/me")))), [
            "できること: GETを送る", "送り先: https://api.example.test/v1/me", "秘密: Bearerトークンとして送る", "回数: 1時間に120回まで",
        ])
        XCTAssertEqual(said(Rule(name: "r", allows: .http(.init(host: "a.test", methods: [.put], path: "/", auth: .basic, maxBody: 0)))), [
            "できること: PUTを送る", "送り先: https://a.test/", "秘密: ユーザー名と一緒に、Basic認証で送る", "本文: 付けられません", "回数: 1時間に120回まで",
        ])
        XCTAssertEqual(said(Rule(name: "r", perHour: 1, allows: .signGit)), ["できること: Gitのコミット、タグ、署名付きpushへの署名。リポジトリは選べません", "回数: 1時間に1回まで"])
    }

    func testTheDaysOfARuleAreCounted() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), day = 86400.0
        func rule(_ days: Double?) -> Rule {
            var r = Rule(name: "r", allows: .signGit)
            r.until = days.map { now + $0 * day }
            return r
        }
        for (days, left, ending) in [(30.0, 30, false), (7.1, 8, false), (7, 7, true), (0.1, 1, true), (0, 0, true), (-3, 0, true), (45, 0, true)] {
            XCTAssertEqual(rule(days).daysLeft(now), left, "\(days)")
            XCTAssertEqual(rule(days).isEnding(now), ending, "\(days)")
        }
        XCTAssertNil(rule(nil).daysLeft(now))
        XCTAssertFalse(rule(nil).isEnding(now))
        var r = Rule(name: "r", perHour: 1, allows: .signGit)
        r.until = Date.now + 2.5 * day
        XCTAssertEqual(r.facts.last.map { "\($0): \($1)" }, "期限: あと3日")
        r.until = .distantPast
        XCTAssertEqual(r.facts.last.map { "\($0): \($1)" }, "期限: 切れています。延長するまで使えません")
        XCTAssertTrue(Use.Result.ended.refused)
    }

    func testARecordSaysWhoseSecretItWas() {
        func said(_ rule: String?, _ about: String?) -> String? { Use(time: Date(), process: 1, programs: [], rule: rule, about: about, result: .signed).target }
        XCTAssertEqual(said("Git", "「Work」"), "「Work」のルール「Git」")
        XCTAssertEqual(said(nil, "「Work」のメモ"), "「Work」のメモ")
        XCTAssertNil(said(nil, nil))
    }

    func testAKeyThatSignsIsNotSaidToOpenServersOnly() async throws {
        let m = try await opened()
        try await m.makeSSHKey(title: "Key")
        try await m.add(.sshKey, login("Old", secret: "not a key we can use"), request: UUID())
        XCTAssertTrue(try item(m, "Key").whoHoldsTheKey.contains("署名できます"))
        XCTAssertTrue(try item(m, "Old").whoHoldsTheKey.hasPrefix("これを持つ人は、サーバーに入れます"))
    }

    // MARK: Stopping a rule

    private func rules(_ names: [String]) async throws -> AppModel {
        let m = try await opened()
        try await m.add(.token, login("Token", secret: token), request: UUID())
        for n in names { try await m.allow(Rule(name: n, allows: .http(.init(host: "api.example.test", path: "/\(n)"))), for: m.items[0]) }
        m.selection = m.items[0].id
        return m
    }

    func testASecondClickStopsNothingElseAndIsNoFailure() async throws {
        let m = try await rules(["one", "two", "three"]), all = m.items[0].rules, hold = Hold(rig, .removeRule)
        m.readingTime = .milliseconds(700)
        let first = Task { await m.stopAsked(all[0], of: m.items[0]) }
        await fulfillment(of: [hold.reached])
        for r in all.prefix(2) { await m.stopAsked(r, of: m.items[0]) }
        XCTAssertEqual(m.asking.outcome, .none)
        hold.release()
        await eventually { m.items[0].rules.count == 2 }
        await eventually { m.settling }
        await m.stopAsked(all[1], of: m.items[0]) // it stands where the first one was
        await first.value
        XCTAssertEqual(m.items[0].rules.map(\.name), ["two", "three"])
        XCTAssertEqual(m.asking.outcome, .done("ルール「one」をやめました。もう使えません"))
        await m.stopAsked(all[1], of: m.items[0])
        XCTAssertEqual(m.items[0].rules.map(\.name), ["three"], "and later it works")
    }

    func testAFailureNamesTheRuleThatMayStillCount() async throws {
        let m = try await rules(["one", "two"])
        rig.engine.failing.withLock { $0[.removeRule] = .storage }
        await m.stopAsked(m.items[0].rules[1], of: m.items[0])
        guard case .failed(let text) = m.asking.outcome else { return XCTFail("\(m.asking.outcome)") }
        XCTAssertTrue(text.hasPrefix("ルール「two」は、まだ使えるかもしれません。ディスク"), text)
        XCTAssertFalse(m.stopping || m.settling, "it can be tried again")
    }

    func testStoppingARuleAsksNothing() async throws {
        let m = try await opened()
        try await m.makeSSHKey(title: "Key")
        let key = try item(m, "Key")
        XCTAssertEqual(m.main, .copyPublicKey)
        try await m.allow(try XCTUnwrap(RuleDraft(for: key, among: m.items).rule), for: key)
        let asked = rig.touch.texts.count
        rig.touch.owner = .no
        let rule = try XCTUnwrap(m.selected?.rules.first)
        await m.stopAsked(rule, of: try XCTUnwrap(m.selected))
        XCTAssertEqual(m.selected?.rules, [])
        XCTAssertEqual(m.asking.outcome, .done("ルール「Git」をやめました。もう使えません"))
        XCTAssertEqual(rig.touch.texts.count, asked)
    }

    // MARK: Commands

    func testCommandsMeanTheSameToEveryShell() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let words = ["plain-1.0/x", "", "-x", "a b", "it's", "$(touch x)", "`id`", "a\\b", "\\'", "''", "!!", "~", "*", "a\"b", "日本語 の 名前", ";&|<>", "=x", "{a,b}", "#x", "%d"]
        for shell in ["/bin/sh", "/bin/zsh", "/bin/bash", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"] where FileManager.default.isExecutableFile(atPath: shell) {
            for w in words { XCTAssertEqual(try run([shell, "-c", "/usr/bin/printf %s \(w.shellWord)"], home: root).text, w, "\(shell) \(w.shellWord)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "x").path))
    }

    func testTheCommandOfARuleIsWhatVltReads() {
        func command(_ name: String, _ path: String, _ methods: Set<Rule.Http.Method> = [.get]) -> String? {
            Rule(name: name, allows: .http(.init(host: "a.test", methods: methods, path: path))).command
        }
        XCTAssertEqual(command("status", "/v1/me"), "vlt http status GET /v1/me")
        XCTAssertEqual(command("my rule", "/v1/*", [.delete, .post]), "vlt http 'my rule' POST '/v1/続き'")
        XCTAssertNil(command("a\u{202E}b", "/v1/me"), "it would look like another name")
        func body(_ methods: Set<Rule.Http.Method>, _ most: Int = 1) -> Bool { Rule(name: "r", allows: .http(.init(host: "a.test", methods: methods, path: "/", maxBody: most))).commandMayHaveBody }
        XCTAssertEqual([body([.get, .head]), body([.get, .post]), body([.delete]), body([.post], 0)], [false, true, true, false])
        XCTAssertNil(Rule(name: "Git", allows: .signGit).command)
    }

    /// In a home of its own: the owner's settings are not touched.
    func testTheStepsForGitAndTheTerminalDoWhatTheySay() throws {
        let home = root!, repository = root.appending(path: "repository"), bin = root.appending(path: "Some App.app/Contents/Helpers")
        for f in [home.appending(path: ".gluon-dev"), repository, bin] { try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }
        XCTAssertEqual(try run(["/bin/zsh", "-c", Setup.gitProgram], home: home).text, "")
        let program = home.appending(path: ".gluon-dev/sign")
        XCTAssertEqual(try String(contentsOf: program, encoding: .utf8), "#!/bin/sh\nSSH_AUTH_SOCK=\"$HOME/.gluon-dev/agent.sock\" exec /usr/bin/ssh-keygen \"$@\"\n")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: program.path))
        _ = try run(["/usr/bin/git", "init", "-q"], home: home, in: repository)
        XCTAssertEqual(try run(["/bin/zsh", "-c", Setup.git(publicKey: "ssh-ed25519 AAAAdummy+/=")], home: home, in: repository).text, "")
        for (name, want) in [("gpg.format", "ssh"), ("gpg.ssh.program", program.path), ("user.signingkey", "key::ssh-ed25519 AAAAdummy+/="), ("commit.gpgsign", "true")] {
            XCTAssertEqual(try run(["/usr/bin/git", "config", "--local", name], home: home, in: repository).text, want + "\n")
        }
        let vlt = bin.appending(path: "vlt")
        try Data("#!/bin/sh\necho found\n".utf8).write(to: vlt)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vlt.path)
        XCTAssertEqual(try run(["/bin/zsh", "-c", try XCTUnwrap(Setup.path(helpers: bin.path)).zsh], home: home).text, "")
        XCTAssertEqual(try run(["/bin/zsh", "-c", "source ~/.zshrc; vlt"], home: home).text, "found\n")
        for bad in ["", "relative", "/a/$(x)", "/a'b", "/a\"b", "/a:b"] { XCTAssertNil(Setup.path(helpers: bad), bad) }
    }

    func testTheReadmeHasTheSameSteps() throws {
        for (name, key) in [("README.md", "YOUR PUBLIC KEY"), ("README.ja.md", "公開鍵")] {
            let readme = try String(contentsOf: URL(filePath: #filePath).appending(path: "../../../\(name)").standardized, encoding: .utf8)
            XCTAssertTrue(readme.contains(Setup.gitProgram + "\n"), name)
            XCTAssertTrue(readme.contains(Setup.git(publicKey: key) + "\n"), name)
        }
    }

    // MARK: References

    func testEveryReferenceShownWorksAndNoOtherItemsAre() async throws {
        let m = try await opened(), vlt = CLIClient(rig.transport(as: .cli))
        func add(_ kind: Kind, _ title: String, fields: [String] = []) async throws {
            var d = Draft()
            (d.kind, d.title, d.username, d.secret, d.notes) = (kind, title, "me", token, "note")
            if kind == .login { d.oneTimeCode = "JBSWY3DPEHPK3PXP" }
            d.fields = fields.map { var f = Draft.Field(name: $0); f.value = "value of \($0)"; return f }
            try await m.add(kind, d.patch, request: UUID())
        }
        try await add(.login, "It's $HOME \"x\"", fields: ["a", "twice", "twice", "username", "x/y", "日本 語", "b\u{202E}c"])
        try await add(.token, "Token")
        try await add(.note, "Note")
        for title in ["a/b", "Same", "Same", "hid\u{200B}den"] { try await add(.login, title) }
        func read(_ r: String) async -> String? { try? await background { try vlt.read(r) } }
        let odd = try item(m, "It's $HOME \"x\"")
        XCTAssertEqual(odd.references(among: m.items).map(\.label), ["パスワード", "コード", "a", "日本 語", "メモ"], "a doubled name means nothing")
        for title in ["It's $HOME \"x\"", "Token", "Note"] {
            let i = try item(m, title)
            XCTAssertNil(i.whyNoReference(among: m.items))
            for r in i.references(among: m.items) {
                let got = await read(r.text)
                XCTAssertNotNil(got, r.text)
                XCTAssertEqual(try run(["/bin/zsh", "-c", "/usr/bin/printf %s \(r.command.dropFirst("vlt read ".count))"], home: root).text, r.text)
            }
        }
        for i in m.items where ["a/b", "Same"].contains(i.title) {
            XCTAssertNotNil(i.whyNoReference(among: m.items))
            XCTAssertEqual(i.references(among: m.items), [])
            let got = await read("op://Gluon/\(i.title)/password")
            XCTAssertNil(got)
        }
        XCTAssertNotNil(try item(m, "hid\u{200B}den").whyNoReference(among: m.items))
    }

    // MARK: Warnings

    func testWhatIsLostIsNamed() async throws {
        let m = try await opened()
        let fill = FillClient(rig.transport(as: .autofill))
        func make() async throws {
            let n = FillClient.NewPasskey(site: "example.com", userName: "hanako", userHandle: Data([1]), excluded: [], algorithms: [-7])
            _ = try await background { try fill.create(n) }
        }
        try await make()
        await eventually { m.items.count == 1 }
        XCTAssertNil(m.items[0].twinsNote(among: m.items))
        XCTAssertEqual(m.items[0].lostByDeleting, "パスキー1件が消えます。元に戻せません。\n\n消えるパスキー:\n・example.com（hanako）\n\nサイトのアカウントは消えません。ただし、ほかに入る方法がなければ、アカウントに入れなくなります。先に、別の方法で入れるか確かめてください。")
        rig.clock.advance(.seconds(301)) // no longer the same wish
        try await make()
        await eventually { m.items.count == 2 }
        XCTAssertEqual(m.items.map(\.title), ["example.com", "example.com 2"])
        XCTAssertTrue(try XCTUnwrap(m.items[0].twinsNote(among: m.items)).contains("「example.com 2」にもあります"))
    }

    func testManyPasskeysAreCutButCounted() {
        let i = Item(id: Data(), revision: Data(), kind: .login, title: "t", username: "", sites: [], hasSecret: false, hasNotes: false, hasCode: false, fields: [], passkeys: (1...7).map { .init(site: "\($0).test", user: "") })
        XCTAssertTrue(i.lostByDeleting.contains("・5.test（ユーザー名なし）\n・ほか2件"))
        XCTAssertFalse(i.lostByDeleting.contains("6.test"))
    }
}

/// The screens of the same.
@MainActor final class UseScreenTests: ScreenCase {
    private let token = "dummy-Zx7Kq2mVt9RbZ4wLsP3n"
    private func says(_ text: String, _ w: NSWindow) -> Bool { spoken(w.contentView).contains { $0.text.contains(text) } }
    private func withToken(_ secret: String? = nil) async throws -> AppModel {
        let m = try await opened()
        try await m.add(.token, login("Token", secret: secret ?? token), request: UUID())
        return m
    }
    private func fill(_ w: NSWindow, _ texts: [String: String]) async throws {
        for (name, text) in texts {
            let field = try XCTUnwrap(fields(w).first { $0.accessibilityLabel() == name || $0.placeholderString == name }, name)
            w.makeFirstResponder(field)
            (w.firstResponder as? NSTextView)?.selectAll(nil)
            try await type(text, w)
        }
    }
    private func fields(_ w: NSWindow) -> [NSTextField] {
        func all(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(all) }
        return w.contentView.map(all)?.filter(\.isEditable) ?? []
    }

    func testARuleIsMadeWithTheKeyboardAndAllOfItIsAsked() async throws {
        let m = try await withToken()
        let w = try await show(RuleSheet(model: m, item: m.items[0]))
        XCTAssertFalse(try isOn("保存", w), "nothing is filled in")
        try await type("status", w) // the keyboard is in the first field
        try await fill(w, ["api.example.com": "api.example.test", "/v1/me": "/v1/*"])
        XCTAssertTrue(try isOn("保存", w))
        press("保存", in: w)
        await eventually { m.items[0].rules.count == 1 }
        let rule = try XCTUnwrap(m.items[0].rules.first)
        XCTAssertEqual(rule.http, .init(host: "api.example.test", path: "/v1/*"))
        XCTAssertEqual(rule.name, "status")
        XCTAssertTrue(try XCTUnwrap(rig.touch.texts.last).contains("https://api.example.test/v1/*"))
        try await settle()
        w.contentView = nil // as when the sheet goes
        try await settle()
        XCTAssertFalse(m.hasUnsaved)
        guard case .done(let text) = m.asking.outcome else { return XCTFail("\(m.asking.outcome)") }
        XCTAssertTrue(text.contains("「status」を30日間許しました"))
    }

    func testARuleIsChangedInItsPlaceAndANoChangesNothing() async throws {
        let m = try await withToken()
        try await m.allow(Rule(name: "status", allows: .http(.init(host: "api.example.test", path: "/v1/me"))), for: m.items[0])
        let before = m.items[0].rules, w = try await show(RuleSheet(model: m, item: m.items[0], rule: before[0]))
        XCTAssertTrue(says("開いています", w), "all of a rule that exists is in view")
        w.makeFirstResponder(try XCTUnwrap(fields(w).first { $0.stringValue == "120" }))
        (w.firstResponder as? NSTextView)?.selectAll(nil)
        try await type("5", w)
        rig.touch.owner = .no
        press("保存", in: w)
        try await settle()
        await eventually { says("何も変えていません", w) }
        XCTAssertEqual(m.items[0].rules, before)
        await eventually { w.firstResponder is NSTextView } // the keyboard is back where it was
        rig.touch.owner = .yes
        press("保存", in: w)
        await eventually { m.items[0].rules.first?.perHour == 5 }
        XCTAssertEqual(m.items[0].rules.map(\.id), before.map(\.id))
    }

    func testANewKeyIsOfferedOnlyWhileNothingElseIsTyped() async throws {
        let m = try await opened()
        var made: [String] = []
        let w = try await show(EditorSheet(model: m, name: "Work") { made.append($0) })
        XCTAssertFalse(says("Git用の鍵を新しく作る", w), "that is for a key only")
        func kinds(_ v: NSView) -> NSSegmentedControl? { v as? NSSegmentedControl ?? v.subviews.lazy.compactMap(kinds).first }
        let kind = try XCTUnwrap(w.contentView.flatMap(kinds))
        kind.selectedSegment = try XCTUnwrap((0..<kind.segmentCount).first { kind.label(forSegment: $0) == "SSH鍵" })
        kind.sendAction(kind.action, to: kind.target)
        try await settle()
        press("貼り付けずに、Git用の鍵を新しく作る…", in: w)
        XCTAssertEqual(made, ["Work"])
        press("＋ メモ", in: w)
        try await settle()
        try await type("typed", w)
        XCTAssertFalse(says("Git用の鍵を新しく作る", w), "it would be lost")
    }

    func testASlipIsToldBesideItsFieldAndNobodyIsAsked() async throws {
        let m = try await withToken()
        let w = try await show(RuleSheet(model: m, item: m.items[0])), asked = rig.touch.texts.count
        try await type("status", w)
        try await fill(w, ["api.example.com": "localhost"])
        XCTAssertFalse(says("localhostと", w), "still typing")
        heard = []
        try await fill(w, ["/v1/me": "v1"])
        await eventually { says("localhostと", w) && heard.contains { $0.contains("localhostと") } } // it was left
        press("保存", in: w)
        try await settle()
        await eventually { says("「/」で始めてください", w) }
        XCTAssertEqual(rig.touch.texts.count, asked)
        XCTAssertEqual(m.items[0].rules, [])
    }

    func testASecretThatCanBeGuessedIsToldBesideHowItIsSent() async throws {
        let m = try await withToken("83920174")
        let w = try await show(RuleSheet(model: m, item: m.items[0]))
        try await type("status", w)
        try await fill(w, ["api.example.com": "api.example.test", "/v1/me": "/v1/me"])
        XCTAssertFalse(says("Bearerトークン（多くのAPI）", w), "folded away")
        press("保存", in: w)
        try await settle()
        await eventually { says("推測できない長い", w) }
        await eventually { says("開いています", w) } // its field is unfolded
        await eventually { w.firstResponder is NSTextView } // the keyboard is not lost
    }

    /// In the default window the form of a rule that is changed is taller than its sheet.
    func testWhatBecameOfARuleIsInViewHoweverSmallTheSheet() async throws {
        let m = try await withToken("83920174")
        let new = RuleSheet(model: m, item: m.items[0])
        var w = try await show(new.environment(\.room, 436).frame(maxHeight: .infinity, alignment: .top), 436)
        try await type("status", w)
        try await fill(w, ["api.example.com": "api.example.test", "/v1/me": "/v1/me"])
        press("保存", in: w)
        try await settle()
        await eventually { inView("推測できない長い", w, above: 60) }

        try await m.add(.token, login("Good", secret: token), request: UUID())
        func good() -> Item { m.items.first { $0.title == "Good" }! }
        try await m.allow(Rule(name: "status", allows: .http(.init(host: "api.example.test", path: "/v1/me"))), for: good())
        for room in [CGFloat(576), 436] {
            w = try await show(RuleSheet(model: m, item: good(), rule: good().rules[0]).environment(\.room, room).frame(maxHeight: .infinity, alignment: .top), room)
            w.makeFirstResponder(try XCTUnwrap(fields(w).first { $0.stringValue == "\(good().rules[0].perHour)" }))
            (w.firstResponder as? NSTextView)?.selectAll(nil)
            try await type("5", w)
            rig.touch.owner = .silent
            press("保存", in: w)
            try await settle()
            await eventually { inView("確認を待っています", w) }
            press("やめる", in: w) // the link beside it: the other one is off
            try await settle()
            await eventually { inView("何も変えていません", w) }
            rig.touch.owner = .yes
            var other = good().rules[0]
            other.perHour += 1
            try await m.allow(other, for: good())
            press("保存", in: w)
            try await settle()
            await eventually { inView("ほかの場所で先に変更されました", w) }
        }
    }

    func testALockTakesARuleThatIsBeingMade() async throws {
        let m = try await withToken()
        let w = try await show(RuleSheet(model: m, item: m.items[0]))
        try await type("status", w)
        try await fill(w, ["api.example.com": "api.example.test", "/v1/me": "/v1/me"])
        rig.touch.owner = .silent
        let asked = rig.touch.texts.count
        press("保存", in: w)
        await eventually { rig.touch.texts.count == asked + 1 } // half a second is not always enough
        XCTAssertTrue(m.hasUnsaved)
        await m.locked()
        // The window cannot know whether the yes had just come, so it does not say that nothing was saved.
        XCTAssertEqual(m.notice, "保存できたか確認できません。開いて中身を見てください")
        XCTAssertEqual(m.asking.outcome, .none)
        rig.touch.owner = .yes
        try await m.unlock(.password(password))
        XCTAssertEqual(m.items[0].rules, [])
        XCTAssertEqual(m.asking.outcome, .none, "nothing is told of what was before")
    }

    func testAKeyIsMadeAndItsPublicPartIsCopiedByReturn() async throws {
        let m = try await opened()
        let sheet = try await show(MakeKeySheet(model: m))
        let asked = rig.touch.texts.count
        press("鍵を作る", in: sheet)
        await eventually { m.items.count == 1 }
        XCTAssertEqual(rig.touch.texts.count, asked)
        let key = try XCTUnwrap(m.selected?.publicKey), w = try await whole(m)
        XCTAssertTrue(says(key, w))
        try await enter(w)
        XCTAssertEqual(clipped, [key])
        XCTAssertEqual(m.asking.outcome, .done("公開鍵をコピーしました"))
        XCTAssertEqual(rig.touch.texts.count, asked, "it is no secret")
        XCTAssertTrue(says("Gitの署名を許す…", w))
        let help = try await show(GitSheet(model: m, item: m.selected!))
        XCTAssertTrue(says("まだ署名を許していません", help))
        press("2つ目のコマンドをコピー", in: help)
        XCTAssertEqual(clipped.last, Setup.git(publicKey: key))
    }

    func testARuleIsShownWithItsCommandAndStopped() async throws {
        let m = try await withToken()
        try await m.allow(Rule(name: "my rule", allows: .http(.init(host: "api.example.test", path: "/v1/me"))), for: m.items[0])
        m.selection = m.items[0].id
        let w = try await whole(m)
        XCTAssertTrue(says(Rule.anybody + Rule.unlimited, w), "who may use it")
        await m.copyAsked(.secret)
        press("AIに渡すコマンドをコピー", in: w)
        XCTAssertEqual(clipped, ["vlt http 'my rule' GET /v1/me"])
        XCTAssertEqual(m.asking.outcome, .done("AIに渡すコマンドをコピーしました"), "the token is no longer there")
        press("トークンの指し方をコピー", in: w)
        XCTAssertEqual(clipped.last, "op://Gluon/Token/credential")
        rig.touch.owner = .no
        press("ルール「my rule」をやめる", in: w)
        await eventually { m.items[0].rules.isEmpty }
        try await settle()
        XCTAssertFalse(says("AIに渡すコマンド", w))
    }

    func testACommandCopiedInASheetTakesBackWhatWasSaidOfTheToken() async throws {
        let m = try await withToken()
        m.selection = m.items[0].id
        await m.copyAsked(.secret)
        guard case .done = m.asking.outcome else { return XCTFail("\(m.asking.outcome)") }
        let w = try await show(TerminalSheet(model: m, helpers: "/Applications/Gluon.app/Contents/Helpers"))
        press("試すコマンドをコピー", in: w)
        XCTAssertEqual(m.asking.outcome, .none)
    }

    func testWhatBecameOfItIsInViewWhereItWasAskedFor() async throws {
        let m = try await withToken()
        for n in ["one", "two"] { try await m.allow(Rule(name: n, allows: .http(.init(host: "api.example.test", methods: [.post], path: "/\(n)"))), for: m.items[0]) }
        m.selection = m.items[0].id
        let w = try await whole(m)
        XCTAssertTrue(says("--stdin", w), "how to send a body")
        await m.showAsked(.secret)
        m.asking.say("up here")
        try await settle()
        await eventually { inView("up here", w) }
        XCTAssertEqual(spoken(w.contentView).count { $0.text == "up here" }, 1, "told once")
        try await scroll(w, toEnd: true)
        XCTAssertTrue(inView("up here", w), "also down there")
        XCTAssertEqual(spoken(w.contentView).count { $0.text == "up here" }, 1, "and still once")
        heard = []
        press("トークンの指し方をコピー", in: w)
        try await settle()
        await eventually { inView("トークンの指し方をコピーしました", w) }
        XCTAssertEqual(heard, ["トークンの指し方をコピーしました"])
        rig.engine.failing.withLock { $0[.removeRule] = .storage }
        press("ルール「two」をやめる", in: w)
        try await settle()
        XCTAssertEqual(m.items[0].rules.count, 2)
        XCTAssertTrue(inView("ルール「two」は、まだ使えるかもしれません", w))
    }

    func testTheRecordIsExplainedWithoutTheAgent() async throws {
        let m = try await opened(), setup = AgentSetup(AlwaysThere(), signed: true, placed: false, greet: {})
        await setup.look()
        XCTAssertEqual(setup.step, .misplaced)
        let chrome = ChromePage(ChromeSetup(app: URL(filePath: "/Applications/Gluon.app"), chrome: root))
        let w = try await show(SettingsView(model: m, setup: setup, chrome: chrome, suggestions: Suggestions(m, NoSuggestions()), tab: .constant(.activity)))
        XCTAssertTrue(says("今は出せません", w))
        XCTAssertFalse(says("文字の大きさ", w), "not the first page")
    }

    func testTheBrowserSettingsSayWhatMacOSGetsAndWhatChromeNeeds() async throws {
        let suite = "gluon-test-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = try await opened(), chrome = ChromePage(ChromeSetup(app: URL(filePath: "/Applications/Gluon.app"), chrome: root))
        let s = Suggestions(m, NoSuggestions(), defaults: defaults)
        s.set(false)
        await s.running?.value
        let w = try await show(SettingsPage(height: 1500) { BrowserSettings(chrome: chrome, suggestions: s, placed: true) }, 1500)
        for text in [
            "サイトのアドレス、ユーザー名、項目を見分ける番号", "この機能拡張は入力をしません", "Safariの機能拡張", "Chromeでは、まだ試していません", "Macの設定でGluonがオフの間は",
            "オフに戻すと拡張機能も止まる", "開いていたページは、読み込み直して", "ソースのフォルダから",
        ] { XCTAssertTrue(says(text, w), text) }
    }

    func testEditingSaysBeforeAndAfterThatRulesStop() async throws {
        let m = try await withToken()
        try await m.allow(Rule(name: "status", allows: .http(.init(host: "api.example.test", path: "/v1/me"))), for: m.items[0])
        let w = try await show(EditorSheet(model: m, item: m.items[0]))
        XCTAssertTrue(heard.contains { $0.contains("ルール1件が止まります") && $0.contains("「status」") }, "\(heard)")
        w.makeFirstResponder(try XCTUnwrap(fields(w).first { $0.stringValue == "Token" }))
        try await type("New", w)
        press("保存", in: w)
        await eventually { m.items[0].rules.isEmpty }
        try await settle()
        guard case .done(let text) = m.asking.outcome else { return XCTFail("\(m.asking.outcome)") }
        XCTAssertTrue(text.contains("ルール1件が止まりました"))
    }

    func testARestoreSaysBeforeAndAfterThatRulesGo() async throws {
        let m = try await withToken()
        try await m.allow(Rule(name: "status", allows: .http(.init(host: "api.example.test", path: "/v1/me"))), for: m.items[0])
        let place = root.appending(path: "a.gluonbackup")
        _ = try await m.backup(to: place, .password(password))
        m.lockToRestore()
        let j = try XCTUnwrap(m.job)
        j.choose(place)
        j.entry.text = password
        await j.next()
        var w = try await whole(m)
        XCTAssertTrue(says("ルールは、全部外れます", w))
        await j.next()
        j.password = other
        await eventually { j.ready }
        await j.next()
        XCTAssertEqual(j.page, .save)
        j.later()
        XCTAssertEqual(j.page, .done)
        w = try await whole(m)
        XCTAssertTrue(says("ルールは、全部外れました", w))
        XCTAssertEqual(m.items[0].rules, [])
    }

    func testTheRecordIsThereOnlyWhileTheVaultIsOpen() async throws {
        let m = try await withToken()
        let w = try await show(SettingsPage(height: 480) { ActivitySettings(model: m) })
        XCTAssertTrue(says("まだ使われていません", w))
        let vlt = CLIClient(rig.transport(as: .cli))
        _ = try await background { try vlt.read("op://Gluon/Token/credential") }
        _ = try? await background { try vlt.read("op://Gluon/none/credential") }
        press("更新", in: w)
        await eventually { m.activity.count == 2 }
        try await settle()
        await eventually { says("許可されたので、中身を渡しました", w) }
        XCTAssertTrue(says("「Token」の秘密の値", w))
        XCTAssertTrue(says("その名前の項目や欄がないか", w))
        await m.locked()
        try await settle()
        XCTAssertEqual(m.activity, [])
        XCTAssertTrue(says("ロック中は出しません", w))
        XCTAssertFalse(says("許可されたので", w))
    }

    func testTheKeyboardOpensWhatIsFolded() async throws {
        let m = try await opened()
        try await m.add(.login, login("Login", secret: token), request: UUID())
        let w = try await whole(m)
        await eventually { says("ターミナルとAIで使う", w) } // the item's page may come after the window
        XCTAssertFalse(says("自動で使うルール", w), "most logins need none of it")
        press("ターミナルとAIで使う", in: w)
        try await settle()
        await eventually { says("ルールを作る…", w) }
        XCTAssertTrue(says("パスワードの指し方をコピー", w))
    }
}
