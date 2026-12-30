import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

/// Signing for git: the real socket, the real vault, and the real `git` and `ssh-keygen`. Everything lives in
/// a temporary folder, and nobody's own settings, keys or SSH agent are looked at.
@MainActor final class SigningTests: RigCase {
    private var door: SSHDoor!
    private var others: [SSHDoor] = []
    private var folder: URL { root.appending(path: "s", directoryHint: .isDirectory) }
    private var path: String { folder.path + "/agent.sock" }

    override func setUp() async throws {
        // The path of a socket has to be short.
        root = FileManager.default.temporaryDirectory.appending(path: String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        for d in others + [door].compactMap({ $0 }) { d.close() }
        (door, others) = (nil, [])
        try await super.tearDown()
    }

    private func serving(life: Double = 10) async throws -> AppModel {
        let m = try await opened()
        door = SSHDoor(rig.agent, in: folder, life: life)
        XCTAssertTrue(door.tend())
        return m
    }
    private func signing(perHour: Int = 120, life: Double = 10) async throws -> AppModel {
        let m = try await serving(life: life)
        try await m.makeSSHKey(title: "Dummy key")
        try await m.allow(Rule(name: "AI commits", perHour: perHour, allows: .signGit), for: m.items[0])
        return m
    }

    // MARK: Real programs

    private struct Ran {
        let code: Int32
        let out: String
    }
    /// With our own surroundings, not those of whoever runs the tests.
    private func run(_ program: String, _ arguments: [String], agent: String? = nil, fails: Bool = false, line: UInt = #line) async throws -> Ran {
        var env = ["PATH": "/usr/bin:/bin", "HOME": root.path, "GIT_CONFIG_GLOBAL": root.path + "/gitconfig", "GIT_CONFIG_NOSYSTEM": "1", "LC_ALL": "C"]
        if let agent { env["SSH_AUTH_SOCK"] = agent }
        let (root, surroundings) = (root!, env)
        let ran = try await background {
            let (p, out) = (Process(), Pipe())
            (p.executableURL, p.arguments, p.environment, p.currentDirectoryURL) = (URL(filePath: program), arguments, surroundings, root)
            (p.standardInput, p.standardOutput, p.standardError) = (FileHandle.nullDevice, out, out)
            try p.run()
            let all = try out.fileHandleForReading.readToEnd() ?? Data()
            p.waitUntilExit()
            return Ran(code: p.terminationStatus, out: String(decoding: all, as: UTF8.self))
        }
        XCTAssertEqual(ran.code != 0, fails, "\(arguments): \(ran.out)", line: line)
        return ran
    }
    @discardableResult private func git(_ arguments: String..., fails: Bool = false, line: UInt = #line) async throws -> String {
        try await run("/usr/bin/git", ["-C", root.path + "/repo"] + arguments, fails: fails, line: line).out
    }
    /// As README tells the owner to set it up.
    private func repository(_ key: String) async throws {
        let program = root.appending(path: "gluon-sign")
        try Data("#!/bin/sh\nSSH_AUTH_SOCK=\"\(path)\" exec /usr/bin/ssh-keygen \"$@\"\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        try Data("dummy@example.test \(key)\n".utf8).write(to: root.appending(path: "signers"))
        try FileManager.default.createDirectory(at: root.appending(path: "repo"), withIntermediateDirectories: true)
        try await git("init", "-q")
        for (name, value) in [
            ("user.name", "Dummy"), ("user.email", "dummy@example.test"), ("gpg.format", "ssh"), ("gpg.ssh.program", program.path),
            ("user.signingkey", "key::\(key)"), ("gpg.ssh.allowedSignersFile", root.path + "/signers"),
        ] { try await git("config", name, value) }
    }
    private func commit(_ text: String, fails: Bool = false, line: UInt = #line) async throws {
        try await git("commit", "-q", "-S", "--allow-empty", "-m", text, fails: fails, line: line)
    }

    func testGitSignsCommitsAndTagsAndVerifiesThem() async throws {
        let m = try await signing()
        try await repository(try XCTUnwrap(m.items[0].publicKey))
        rig.touch.owner = .no // nobody may be asked
        let asked = rig.touch.texts.count
        try await commit("one")
        let verified = try await git("verify-commit", "HEAD")
        XCTAssertTrue(verified.contains("Good \"git\" signature for dummy@example.test with ED25519 key"), verified)
        try await git("tag", "-s", "v1", "-m", "tag")
        try await git("verify-tag", "v1")
        XCTAssertEqual(rig.touch.texts.count, asked)
        // Another key must not verify, or the lines above would prove nothing.
        try await m.makeSSHKey(title: "Other")
        try Data("dummy@example.test \(try XCTUnwrap(m.selected?.publicKey))\n".utf8).write(to: root.appending(path: "signers"))
        try await git("verify-commit", "HEAD", fails: true)

        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), [.signed, .signed])
        XCTAssertEqual(m.activity.map(\.rule), ["AI commits", "AI commits"])
        XCTAssertEqual(m.activity.map(\.about), ["「Dummy key」", "「Dummy key」"])
        let programs = m.activity[0].programs
        XCTAssertEqual(programs.first, "ssh-keygen")
        XCTAssertTrue(programs.dropFirst().first?.hasPrefix("git") ?? false, "\(programs)")
    }

    func testALockedVaultRefusesAtOnceAndAsksNobody() async throws {
        let m = try await signing()
        try await repository(try XCTUnwrap(m.items[0].publicKey))
        try await commit("open")
        let asked = rig.touch.texts.count
        // Even if the vault itself is busy.
        let hold = Hold(rig, .lock)
        rig.agent.lock()
        await fulfillment(of: [hold.reached], timeout: 5)
        let before = ContinuousClock.now
        try await commit("locked", fails: true)
        XCTAssertLessThan(ContinuousClock.now - before, .seconds(5))
        XCTAssertEqual(rig.touch.texts.count, asked)
        XCTAssertEqual(rig.engine.count(.sshAnswer), 2, "the list and the signature from before")
        hold.release()
        await eventually { m.phase == .locked }
        XCTAssertEqual(m.activity, [])
        try await m.unlock(.password(password))
        try await commit("open again")
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.map(\.result), [.signed, .locked, .signed])
        XCTAssertNil(m.activity[1].rule)
    }

    func testRealProgramsGetNothingElse() async throws {
        let m = try await signing()
        let key = try XCTUnwrap(m.items[0].publicKey)
        let listed = try await run("/usr/bin/ssh-add", ["-L"], agent: path)
        XCTAssertEqual(listed.out, "\(key) Gluon\n")
        try Data("\(key)\n".utf8).write(to: root.appending(path: "k.pub"))
        try Data("text".utf8).write(to: root.appending(path: "text"))
        _ = try await run("/usr/bin/ssh-keygen", ["-Y", "sign", "-n", "file", "-f", "k.pub", "text"], agent: path, fails: true)
        for hash in ["sha256", "sha512"] {
            _ = try await run("/usr/bin/ssh-keygen", ["-Y", "sign", "-n", "git", "-O", "hashalg=\(hash)", "-f", "k.pub", "text"], agent: path)
            try FileManager.default.removeItem(at: root.appending(path: "text.sig"))
        }
        _ = try await run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", "mine"])
        for arguments in [["mine"], ["-D"], ["-d", "k.pub"], ["-X"]] { _ = try await run("/usr/bin/ssh-add", arguments, agent: path, fails: true) }
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.filter { $0.result == .notForGit }.map(\.rule), ["AI commits"])
        XCTAssertEqual(m.activity.filter { $0.result == .signed }.count, 2)
        XCTAssertTrue(m.activity.contains { $0.result == .notUnderstood })
        let after = try await run("/usr/bin/ssh-add", ["-L"], agent: path)
        XCTAssertEqual(after.out, listed.out)
    }

    // MARK: Rules

    func testARuleIsShownWholeAndNeedsAYes() async throws {
        let m = try await serving()
        try await m.makeSSHKey(title: "Dummy key")
        XCTAssertEqual(rig.touch.texts, [])
        let rule = Rule(name: "AI\u{202e}「x」", perHour: 7, allows: .signGit)
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.allow(rule, for: m.items[0]) }
        XCTAssertEqual(rig.touch.texts, [
            "Gluonの画面から、「Dummy key」のルール「AI『x』」を保存し、どのプログラムからでも、どのリポジトリにも、Gitのすべての署名（コミット、タグ、署名付きpushなど）を、30日間、確認なしで1時間に7回まで許可",
        ])
        XCTAssertEqual(rig.engine.count(.setRule), 0)
        rig.touch.owner = .yes
        try await m.allow(rule, for: m.items[0])
        var changed = try XCTUnwrap(m.items[0].rules.first)
        XCTAssertEqual(changed.perHour, 7)

        // A change asks again, with all of the new one.
        (changed.name, changed.perHour) = ("AI", 1000)
        try await m.allow(changed, for: m.items[0])
        XCTAssertTrue(rig.touch.texts.last?.contains("ルール「AI」を保存し") ?? false)
        XCTAssertTrue(rig.touch.texts.last?.contains("1時間に1000回まで") ?? false)
        let kept = try XCTUnwrap(m.items[0].rules.first)
        XCTAssertEqual([kept.id, changed.id], [changed.id, changed.id])
        XCTAssertEqual([kept.name, "\(kept.perHour)"], ["AI", "1000"])
        XCTAssertEqual(kept.daysLeft(), 30)
        // To renew is the same question with the same rule, and the days begin again.
        let before = rig.touch.texts.last
        await m.renewAsked(kept, of: m.items[0])
        XCTAssertEqual(rig.touch.texts.last, before)
        XCTAssertEqual(m.items[0].rules.map(\.id), [kept.id])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(m.items[0].rules[0].until), try XCTUnwrap(kept.until))

        // What it takes with it is said before the item changes or goes.
        rig.touch.owner = .no
        await assertThrows(.notConfirmed) { try await m.delete(m.items[0]) }
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「Dummy key」を削除（自動で使うルール1件も消えます）")
        var patch = Patch()
        patch.title = "New"
        await assertThrows(.notConfirmed) { try await m.edit(m.items[0], patch) }
        XCTAssertEqual(rig.touch.texts.last, "Gluonの画面から、「Dummy key」を変更（名前を「New」に、自動で使うルール1件を停止）")

        // Stopping needs no yes.
        let asked = rig.touch.texts.count
        try await m.remove(changed, from: m.items[0])
        XCTAssertEqual(m.items[0].rules, [])
        XCTAssertEqual(rig.touch.texts.count, asked)
    }

    func testAnItemWithoutAUsableKeyIsNotEvenAskedAbout() async throws {
        let m = try await serving()
        for kind in [Kind.login, .sshKey] {
            try await m.add(kind, login("Not a key"), request: UUID())
            let item = try XCTUnwrap(m.selected)
            XCTAssertNil(item.publicKey)
            await assertThrows(.badKey) { try await m.allow(Rule(name: "x", allows: .signGit), for: item) }
        }
        XCTAssertEqual(rig.touch.texts, [])
    }

    func testAKeyFromSshKeygenCanBePastedIn() async throws {
        let m = try await serving()
        _ = try await run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "c", "-f", "mine"])
        var d = Draft()
        (d.kind, d.title, d.secret) = (.sshKey, "Mine", try String(contentsOf: root.appending(path: "mine"), encoding: .utf8))
        try await m.add(.sshKey, d.patch, request: UUID())
        let line = try String(contentsOf: root.appending(path: "mine.pub"), encoding: .utf8)
        XCTAssertEqual(line, "\(try XCTUnwrap(m.items[0].publicKey)) c\n")
    }

    /// The item may change while the question is on screen. The yes was for the item as it was.
    func testAYesCountsOnlyForTheItemAsItWas() async throws {
        let m = try await serving()
        try await m.makeSSHKey(title: "Dummy key")
        let (item, rule) = (m.items[0], Rule(name: "x", allows: .signGit))
        rig.touch.meanwhile = { [rig] in rig!.agent.lock() }
        await assertThrows(.sessionExpired) { try await m.allow(rule, for: item) }
        rig.touch.meanwhile = nil
        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        let session = try await background { [t = rig.transport()] in try XCTUnwrap(try VaultClient(t).look(again: false).open) }
        rig.touch.meanwhile = { [rig] in
            var patch = Patch()
            patch.title = "Other"
            let edit = Message.of(.number(session.number), .bytes(Data(count: 16)), .bytes(item.id), .bytes(item.revision), patch.value)
            _ = try RustVault().call(rig!.engine.handle.withLock { $0 }, .edit, edit)
        }
        await assertThrows(.revisionConflict) { try await m.allow(rule, for: item) }
        XCTAssertEqual(rig.engine.count(.setRule), 0)
    }

    func testOnlyTheWindowMayTouchRulesAndNobodyMaySignOverXPC() async throws {
        let m = try await signing()
        let (item, raw) = (m.items[0], rig.transport())
        let session = try await background { try XCTUnwrap(try VaultClient(raw).look(again: false).open) }
        for program in [Program.autofill, .chromeHost] {
            let c = VaultClient(rig.transport(as: program))
            await assertThrows(.notAllowed) { try await background { try c.allow(session, item, item.rules[0]) } }
            await assertThrows(.notAllowed) { try await background { try c.remove(session, item, item.rules[0]) } }
            await assertThrows(.notAllowed) { try await background { _ = try c.activity(session) } }
        }
        await assertThrows(.sessionExpired) { try await background { _ = try VaultClient(raw).activity(.init(number: 1)) } }
        await assertThrows(.notAllowed) {
            try await background {
                var bytes = [UInt8]()
                Value.list([.number(session.number), .number(0), .bytes(Data([11]))]).write(to: &bytes)
                _ = try raw.send(Op.sshAnswer.rawValue, bytes, nil)
            }
        }
    }

    // MARK: What the agent decides

    private func string(_ s: Data) -> Data { withUnsafeBytes(of: UInt32(s.count).bigEndian) { Data($0) } + s }
    /// A request to sign for git, as `ssh-keygen` sends it.
    private func wanted(_ item: Item) throws -> Data {
        let key = try XCTUnwrap(Data(base64Encoded: String(try XCTUnwrap(item.publicKey).split(separator: " ")[1])))
        let data = [Data("git".utf8), Data(), Data("sha512".utf8), Data(repeating: 7, count: 64)].reduce(Data("SSHSIG".utf8)) { $0 + string($1) }
        return Data([13]) + string(key) + string(data) + Data(count: 4)
    }
    private let caller = CallerChain(process: 7, programs: ["test"])
    private let refused = Data([5])

    func testRemovingEditingAndDeletingStopItAtOnce() async throws {
        let m = try await signing()
        let ask = try wanted(m.items[0]), rule = m.items[0].rules[0]
        func signs() async -> Bool { await rig.agent.ssh(ask, from: caller) != refused }
        func again() async throws { try await m.allow(Rule(name: "AI", allows: .signGit), for: m.items[0]) }
        var signed = await signs()
        XCTAssertTrue(signed)
        try await m.remove(rule, from: m.items[0])
        signed = await signs()
        XCTAssertFalse(signed)
        let none = await rig.agent.ssh(Data([11]), from: caller)
        XCTAssertEqual(none, Data([12, 0, 0, 0, 0]))

        try await again()
        signed = await signs()
        XCTAssertTrue(signed)
        var patch = Patch()
        patch.notes = "note"
        try await m.edit(m.items[0], patch)
        XCTAssertEqual(m.items[0].rules, [])
        signed = await signs()
        XCTAssertFalse(signed)

        try await again()
        signed = await signs()
        XCTAssertTrue(signed)
        try await m.delete(m.items[0])
        signed = await signs()
        XCTAssertFalse(signed)
    }

    func testTheLimitHoldsAcrossLocksAndEndsWithTheHour() async throws {
        let m = try await signing(perHour: 2)
        let ask = try wanted(m.items[0])
        func result() async throws -> Use.Result? {
            _ = await rig.agent.ssh(ask, from: caller)
            try await m.refreshActivity()
            return m.activity.first?.result
        }
        func expect(_ all: Use.Result..., line: UInt = #line) async throws {
            for r in all {
                let got = try await result()
                XCTAssertEqual(got, r, line: line)
            }
        }
        try await expect(.signed)
        rig.clock.advance(.seconds(1800))
        try await expect(.signed, .tooMany)
        m.lock()
        try await m.unlock(.password(password))
        try await expect(.tooMany)
        rig.clock.advance(.seconds(1799))
        try await expect(.tooMany)
        rig.clock.advance(.seconds(1))
        try await expect(.signed, .tooMany)
    }

    /// Work that nobody watches must not keep the vault open.
    func testSigningIsNoSignOfTheOwner() async throws {
        let m = try await signing()
        let ask = try wanted(m.items[0])
        // In small steps, so that only the time since the owner was last there can lock.
        for i in 0..<(8 * 60 * 2) {
            rig.agent.check()
            if i % 60 == 0 {
                let answer = await rig.agent.ssh(ask, from: caller)
                XCTAssertNotEqual(answer, refused)
            }
            rig.clock.advance(.seconds(30))
        }
        rig.agent.check()
        let answer = await rig.agent.ssh(ask, from: caller)
        XCTAssertEqual(answer, refused)
    }

    func testASignatureMadeDuringALockIsKeptBack() async throws {
        let m = try await signing()
        let (ask, agent, caller) = (try wanted(m.items[0]), rig.agent, caller)
        let hold = Hold(rig, .sshAnswer)
        let answer = Task { await agent.ssh(ask, from: caller) }
        await fulfillment(of: [hold.reached], timeout: 5)
        agent.lock()
        hold.release()
        let got = await answer.value
        XCTAssertEqual(got, refused)
        await eventually { m.phase == .locked }
        try await m.unlock(.password(password))
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.first?.result, .locked)
    }

    func testRefusalsCannotPushOutWhatWasSigned() async throws {
        let m = try await signing()
        _ = await rig.agent.ssh(try wanted(m.items[0]), from: CallerChain(process: 8, programs: ["first"]))
        for _ in 0..<250 { _ = await rig.agent.ssh(Data([19]), from: caller) }
        for _ in 0..<250 { _ = await rig.agent.ssh(Data([11]), from: caller) }
        try await m.refreshActivity()
        XCTAssertEqual(m.activity.count, 200)
        XCTAssertEqual(m.activity.last?.programs, ["first"])
        XCTAssertEqual(m.activity.last?.result, .signed)
        XCTAssertEqual(m.activity.last?.process, 8)
        XCTAssertLessThan(abs(try XCTUnwrap(m.activity.last).time.timeIntervalSinceNow), 60)
        XCTAssertTrue(m.activity.dropLast().allSatisfy { $0.result == .notUnderstood })
        m.lock()
        XCTAssertEqual(m.activity, [])
    }

    // MARK: The socket

    private nonisolated static func connect(_ path: String) -> Int32 {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        var (a, wait, yes) = (sockaddr_un(), timeval(tv_sec: 20, tv_usec: 0), Int32(1))
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        let done = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if done == 0 { return s }
        close(s)
        return -1
    }
    /// Sends bytes as they are. Returns what comes back, up to the end or `enough`.
    private func talk(_ bytes: [UInt8], enough: Int = .max, on given: Int32? = nil) async throws -> [UInt8] {
        let path = path
        return try await background {
            let s = given ?? Self.connect(path)
            guard s >= 0 else { throw Failure.unreachable }
            defer { if given == nil { close(s) } }
            _ = bytes.withUnsafeBytes { send(s, $0.baseAddress, $0.count, 0) }
            var (all, part) = ([UInt8](), [UInt8](repeating: 0, count: 4096))
            while all.count < enough {
                let n = recv(s, &part, part.count, 0)
                if n <= 0 { break }
                all += part[..<n]
            }
            return all
        }
    }
    private let list: [UInt8] = [0, 0, 0, 1, 11]
    private let empty: [UInt8] = [0, 0, 0, 5, 12, 0, 0, 0, 0]

    func testTheSocketIsPrivateAndSpeaksInWholeMessages() async throws {
        _ = try await serving()
        func mode(_ p: String) throws -> Int { try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? Int) }
        XCTAssertEqual([try mode(folder.path), try mode(path), try mode(folder.path + "/lock")], [0o700, 0o600, 0o600])

        let two = try await talk(list + list, enough: 18)
        XCTAssertEqual(two, empty + empty)
        let odd = try await talk([0, 0, 0, 2, 11, 0] + list, enough: 14)
        XCTAssertEqual(odd, [0, 0, 0, 1, 5] + empty, "refused, and the next one is still understood")
        let largest = try await talk([0, 0, 0x40, 0] + [UInt8](repeating: 11, count: 0x4000), enough: 5)
        XCTAssertEqual(largest, [0, 0, 0, 1, 5])
        for bad: [UInt8] in [[0, 0, 0, 0], [0, 0, 0x40, 1], [255, 255, 255, 255]] {
            let nothing = try await talk(bad + list)
            XCTAssertEqual(nothing, [], "hangs up")
        }
    }

    func testSlowSilentAndManyCallersHoldUpNobody() async throws {
        _ = try await serving(life: 3)
        // Silent ones, more than there is room for.
        var idle = (0..<40).map { _ in Self.connect(path) }
        XCTAssertFalse(idle.contains(-1))
        defer { idle.forEach { close($0) } }
        let half = Self.connect(path)
        idle.append(half)
        _ = [UInt8]([0, 0]).withUnsafeBytes { send(half, $0.baseAddress, 2, 0) }
        let before = ContinuousClock.now
        for _ in 0..<5 {
            let answer = try await talk(list, enough: 9)
            XCTAssertEqual(answer, empty)
        }
        let oldest = try await talk([], on: idle[0])
        XCTAssertEqual(oldest, [], "had to go")
        XCTAssertLessThan(ContinuousClock.now - before, .seconds(2), "nobody waited for them")
        // One that sends a little again and again is not kept either.
        let ended = try await background {
            var bytes = 0
            for _ in 0..<100 {
                let sent = [UInt8]([0]).withUnsafeBytes { send(half, $0.baseAddress, 1, 0) }
                if sent <= 0 { break }
                bytes += 1
                if bytes == 1 { _ = [UInt8]([0x40]).withUnsafeBytes { send(half, $0.baseAddress, 1, 0) } }
                usleep(100_000)
            }
            return bytes
        }
        XCTAssertLessThan(ended, 60)
        let last = try await talk([], on: idle[39])
        XCTAssertEqual(last, [])
    }

    /// Whoever comes even faster than the ones before can leave.
    func testThereIsALimitForAllThreadsTogether() {
        var (guests, away) = ([SSHDoor.Guest](), [Int32]())
        for n in 0..<100 as Range<Int32> {
            let yes = SSHDoor.admit(n, to: &guests) { away.append($0) }
            XCTAssertEqual(yes, n < 64, "\(n)")
        }
        XCTAssertEqual(guests.map(\.socket), Array(0..<64))
        XCTAssertEqual(guests.filter { !$0.leaving }.count, 31)
        XCTAssertEqual(away, Array(0..<33), "the oldest first")
        guests.removeAll { $0.leaving }
        XCTAssertTrue(SSHDoor.admit(100, to: &guests) { _ in })
    }

    private func callers(_ times: Int, sending bytes: [UInt8]) -> [Int32] {
        (0..<times).map { _ in
            let s = Self.connect(path)
            _ = bytes.withUnsafeBytes { Darwin.send(s, $0.baseAddress, $0.count, 0) }
            return s
        }
    }

    /// Each message makes the vault read every item, so work for nobody would hold up the owner.
    private func leave(_ m: AppModel, line: UInt = #line, _ how: ([Int32]) async throws -> Void) async throws {
        let hold = Hold(rig, .sshAnswer)
        let before = rig.engine.count(.sshAnswer)
        try await how(callers(5, sending: list))
        await fulfillment(of: [hold.reached], timeout: 5)
        try await Task.sleep(for: .seconds(2))
        hold.release()
        await m.start() // waits for no more than the one that had begun
        let answer = try await talk(list, enough: 9)
        XCTAssertEqual(answer, empty, line: line)
        XCTAssertEqual(rig.engine.count(.sshAnswer), before + 2, "the one that had begun, and the last", line: line)
    }
    func testTheVaultDoesNoWorkForCallersWhoHungUp() async throws {
        try await leave(try await serving(life: 60)) { all in
            await self.eventually { self.rig.engine.count(.sshAnswer) == 1 }
            try await Task.sleep(for: .milliseconds(300)) // so that all of them were read
            all.forEach { close($0) }
        }
    }
    func testTheVaultDoesNoWorkForCallersWhoseTimeIsOver() async throws {
        var open = [Int32]()
        defer { open.forEach { close($0) } }
        try await leave(try await serving(life: 1)) { open = $0 }
    }

    func testOnlySoManyWaitForTheVault() async throws {
        _ = try await serving()
        let hold = Hold(rig, .sshAnswer)
        let one = callers(1, sending: list)
        await fulfillment(of: [hold.reached], timeout: 5)
        let more = callers(11, sending: list)
        defer { (one + more).forEach { close($0) } }
        /// How many have an answer already.
        func answered() -> Int {
            var answer = [UInt8](repeating: 0, count: 9)
            return (one + more).filter { recv($0, &answer, 9, MSG_PEEK | MSG_DONTWAIT) == 5 }.count
        }
        await eventually { answered() == 4 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(answered(), 4, "refused at once, and the others wait")
        hold.release()
        var kinds = [Int]()
        for s in one + more { kinds.append(try await talk([], enough: 5, on: s).count) }
        XCTAssertEqual(kinds.filter { $0 == 9 }.count, 8)
        let answer = try await talk(list, enough: 9)
        XCTAssertEqual(answer, empty, "and there is room again")
        XCTAssertEqual(rig.engine.count(.sshAnswer), 9)
    }

    /// A program started by the agent must not get to answer in its place.
    func testNoOtherProgramInheritsTheSocket() async throws {
        _ = try await serving()
        let s = Self.connect(path)
        defer { close(s) }
        _ = try await talk(list, enough: 9, on: s)
        var ours = 0
        for fd in 0..<getdtablesize() {
            var (a, size) = (sockaddr_un(), socklen_t(MemoryLayout<sockaddr_un>.size))
            let named = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) } }
            guard named == 0, a.sun_family == sa_family_t(AF_UNIX), withUnsafeBytes(of: a.sun_path, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == path else { continue }
            ours += 1
            XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
        }
        XCTAssertEqual(ours, 2, "the door, and our connection to it")
    }

    func testALinkInPlaceOfTheLockIsNotFollowed() async throws {
        _ = try await opened()
        let aim = root.appending(path: "aim").path
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.path + "/lock", withDestinationPath: aim)
        door = SSHDoor(rig.agent, in: folder)
        XCTAssertFalse(door.tend())
        XCTAssertNil(node(aim), "nothing was made where it leads")
        XCTAssertNil(node(path))
    }

    func testACallerThatHangsUpDoesNotEndTheAgent() async throws {
        _ = try await serving()
        for _ in 0..<20 {
            let hold = Hold(rig, .sshAnswer)
            let s = Self.connect(path)
            _ = list.withUnsafeBytes { send(s, $0.baseAddress, $0.count, 0) }
            await fulfillment(of: [hold.reached], timeout: 5)
            close(s)
            hold.release()
        }
        let answer = try await talk(list, enough: 9)
        XCTAssertEqual(answer, empty)
    }

    private func node(_ p: String) -> ino_t? {
        var s = stat()
        return lstat(p, &s) == 0 ? s.st_ino : nil
    }

    func testASocketLeftByACrashIsReplacedAndALostOneComesBack() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let old = socket(AF_UNIX, SOCK_STREAM, 0)
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        XCTAssertEqual(withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(old, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }, 0)
        close(old)
        XCTAssertEqual(Self.connect(path), -1, "nobody is there any more")
        _ = try await serving()
        var answer = try await talk(list, enough: 9)
        XCTAssertEqual(answer, empty)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)

        let first = node(path)
        XCTAssertTrue(door.tend())
        XCTAssertEqual(node(path), first, "one that works is left alone")
        try FileManager.default.removeItem(at: folder)
        XCTAssertTrue(door.tend())
        answer = try await talk(list, enough: 9)
        XCTAssertEqual(answer, empty)
        door.close()
        XCTAssertNil(node(path))
    }

    func testNothingIsFollowedOrDeletedThatIsNotOurs() async throws {
        _ = newRig()
        let files = FileManager.default
        let target = root.appending(path: "elsewhere")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        door = SSHDoor(rig.agent, in: folder)
        // A link to nothing, to a file, to a folder, and a file.
        for make in [
            { try files.createSymbolicLink(at: URL(filePath: self.path), withDestinationURL: target) },
            {
                try Data("keep".utf8).write(to: target)
                try files.createSymbolicLink(at: URL(filePath: self.path), withDestinationURL: target)
            },
            { try Data("keep".utf8).write(to: URL(filePath: self.path)) },
        ] {
            try make()
            let before = node(path)
            XCTAssertFalse(door.tend())
            XCTAssertEqual(node(path), before)
            try files.removeItem(atPath: path)
            if files.fileExists(atPath: target.path) { XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8)) }
        }
        XCTAssertTrue(door.tend(), "and once it is gone, it works")
        door.close()

        // The folder itself.
        try files.removeItem(at: folder)
        let other = root.appending(path: "other")
        try files.createDirectory(at: other, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try files.createSymbolicLink(atPath: root.path + "/s", withDestinationPath: other.path)
        XCTAssertFalse(door.tend())
        XCTAssertEqual(try files.contentsOfDirectory(atPath: other.path), [])
        XCTAssertEqual(try files.attributesOfItem(atPath: other.path)[.posixPermissions] as? Int, 0o755)
    }

    func testASecondAgentWaitsForTheFirst() async throws {
        _ = try await serving()
        let first = node(path)
        let second = SSHDoor(rig.agent, in: folder)
        others = [second]
        XCTAssertFalse(second.tend())
        second.close()
        XCTAssertEqual(node(path), first)
        let answer = try await talk(list, enough: 9)
        XCTAssertEqual(answer, empty)
        door.close()
        XCTAssertTrue(second.tend())
        XCTAssertFalse(door.tend())
        let again = try await talk(list, enough: 9)
        XCTAssertEqual(again, empty)
    }

    /// Cut short, it would be another path.
    func testAPathThatIsTooLongIsRefused() async throws {
        _ = newRig()
        let name = String(repeating: "x", count: 100)
        door = SSHDoor(rig.agent, in: root.appending(path: name))
        XCTAssertFalse(door.tend())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [name])
    }
}
