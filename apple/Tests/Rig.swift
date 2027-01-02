import CryptoKit
import Synchronization
import XCTest
@testable import GluonAgentCore
@testable import GluonCore

@MainActor final class FakeClipboard: Clipboard {
    var text: String?
    func put(_ text: String, secret: Bool) { self.text = text }
    func clearOurs() { text = nil }
}

@MainActor final class FakeSurroundings: Surroundings {
    var leave: @MainActor () -> Void = {}
    var screenLocked: Bool? = false
    var idle: Duration? = .zero
    func onLeaving(_ act: @escaping @MainActor () -> Void) { leave = act }
}

final class FakeClock: Sendable {
    private let value = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { value.withLock { $0 } }
    func advance(_ d: Duration) { value.withLock { $0 += d } }
}

/// An owner who does as told, and keys that work like the enclave's but are only software.
@MainActor final class FakeTouch: Touch {
    enum Owner { case yes, no, wrongFinger, silent }
    var owner = Owner.yes
    /// Happens while the prompt is on screen.
    var meanwhile: (@MainActor () async throws -> Void)?
    /// A yes that arrives although the prompt was withdrawn.
    var answersLate = false
    var fingers: Data? = Data([1])
    private(set) var texts: [String] = []
    /// What was offered to choose from, and which one the owner takes.
    private(set) var offered: [[String]] = []
    var choice = 0
    private(set) var cancelled = 0
    private var keys: [Data: (P256.KeyAgreement.PrivateKey, Data?)] = [:]

    func makeKey() throws -> (key: Data, lock: P256.KeyAgreement.PublicKey) {
        let key = P256.KeyAgreement.PrivateKey(), name = Data(UUID().uuidString.utf8)
        keys[name] = (key, fingers)
        return (name, key.publicKey)
    }
    func prompt() -> any Prompt { FakePrompt(self) }

    private final class FakePrompt: Prompt {
        private let touch: FakeTouch
        private var over = false
        private var waiting: CheckedContinuation<Void, any Error>?
        init(_ touch: FakeTouch) { self.touch = touch }

        func confirm(_ text: String) async throws {
            touch.texts.append(text)
            try await touch.meanwhile?()
            if over && !touch.answersLate { throw PromptEnd.withdrawn }
            switch touch.owner {
            case .yes: break
            case .no: throw PromptEnd.cancelled
            case .wrongFinger: throw PromptEnd.failed
            case .silent: try await withCheckedThrowingContinuation { waiting = $0 }
            }
        }
        func agree(_ key: Data, with partner: P256.KeyAgreement.PublicKey, _ text: String) async throws -> SharedSecret {
            try await confirm(text)
            guard let (key, fingers) = touch.keys[key], fingers == touch.fingers else { throw CryptoKitError.authenticationFailure }
            return try key.sharedSecretFromKeyAgreement(with: partner)
        }
        func choose(_ text: String, from names: [String]) async throws -> Int {
            touch.offered.append(names)
            try await confirm(text)
            return touch.choice
        }
        func cancel() {
            if !over { touch.cancelled += 1 }
            over = true
            waiting?.resume(throwing: PromptEnd.withdrawn)
            waiting = nil
        }
    }
}

/// Lets a test see and change what reaches the vault.
final class Watched: VaultEngine {
    /// The vault that was last used.
    let handle = Mutex<UInt64>(0)
    private let used = Mutex<Set<UInt64>>([])
    /// In the order they were asked for, and in the order the vault finished them.
    let ops = Mutex<[Op]>([]), done = Mutex<[Op]>([])
    let failing = Mutex<[Op: Failure]>([:])
    /// The vault does it, but answers with an error.
    let lying = Mutex<[Op: Failure]>([:])
    /// Runs where the vault would be called, before it is.
    let before = Mutex<(@Sendable (Op) -> Void)?>(nil)
    /// Runs on the vault's queue when the vault has answered and nobody has heard it yet.
    let after = Mutex<(@Sendable (Op) -> Void)?>(nil)

    func call(_ handle: UInt64, _ op: Op, _ request: Message) throws -> Data {
        ops.withLock { $0.append(op) }
        self.handle.withLock { $0 = handle }
        _ = used.withLock { $0.insert(handle) }
        before.withLock { $0 }?(op)
        if let f = failing.withLock({ $0[op] }) { throw f }
        let reply = try RustVault().call(handle, op, request)
        done.withLock { $0.append(op) }
        if op == .open { _ = try used.withLock { $0.insert(try Message(reply).number(0)) } }
        after.withLock { $0 }?(op)
        if let f = lying.withLock({ $0[op] }) { throw f }
        return reply
    }
    /// As when the agent's process ends.
    func end() {
        for handle in used.withLock({ $0 }) { _ = try? RustVault().call(handle, .close, .of()) }
    }
    func count(_ op: Op) -> Int { ops.withLock { $0.filter { $0 == op }.count } }
}

/// Stops the vault's queue at one operation, once.
final class Hold: Sendable {
    let reached = XCTestExpectation()
    private let go = DispatchSemaphore(value: 0)
    private let armed = Mutex(true)
    init(_ rig: Rig, _ at: Op) {
        rig.engine.before.withLock {
            $0 = { [self] op in
                guard op == at, armed.withLock({ a in defer { a = false }; return a }) else { return }
                reached.fulfill()
                go.wait()
            }
        }
    }
    func release() { go.signal() }
}

/// A client without a connection, so that a test decides exactly when it comes and goes.
final class Caller: Listening {
    let id = UUID()
    let program: Program
    init(_ program: Program = .app) { self.program = program }
    let caller = CallerChain(process: 1, programs: ["vlt", "sh"])
    @MainActor func ended(_ session: UInt64) {}
    @MainActor func opened() {}
    @MainActor func changed() {}
}

/// The rules that the agent wrote down.
@MainActor final class Written { var all: [Rules] = [] }

/// The agent as it is shipped, behind a real XPC connection. Only what surrounds it is ours.
@MainActor final class Rig {
    static let build = "test"
    let engine = Watched()
    let touch = FakeTouch()
    let around = FakeSurroundings()
    let clipboard = FakeClipboard()
    let clock = FakeClock()
    let kept = Written()
    let agent: Agent
    private let doors: [Program: Remembering]
    private let listeners: [Program: NSXPCListener]

    /// The empty group selects notes in files, which only the library linked into the tests can do.
    init(_ folder: URL, promptLimit: Duration = .seconds(30), team: String? = nil, courier: Courier = Courier(), time: @escaping @Sendable () -> Date = { Date() }, keeper: Keeper? = nil, phone: PhoneLine? = nil, syncer: Syncer? = nil, leaks: Leaks? = nil, own: OwnPasskeys? = nil) {
        agent = Agent(
            folder: folder, group: "", build: Self.build, engine: engine, touch: touch, around: around, clipboard: clipboard,
            courier: courier, promptLimit: promptLimit, clock: { [clock] in clock.now }, time: time, keep: { [kept] in kept.all.append($0) }, keeper: keeper, phone: phone, syncer: syncer, leaks: leaks, own: own)
        var (doors, listeners) = ([Program: Remembering](), [Program: NSXPCListener]())
        for p in [Program.app, .autofill, .chromeHost, .safari, .cli] {
            let door = Door(agent, for: p)
            let l = team.flatMap { door.listener(team: $0) { _ in .anonymous() } } ?? .anonymous()
            doors[p] = Remembering(door)
            l.delegate = doors[p]
            l.activate()
            listeners[p] = l
        }
        (self.doors, self.listeners) = (doors, listeners)
    }

    func connection(as program: Program = .app) -> NSXPCConnection { NSXPCConnection(listenerEndpoint: listeners[program]!.endpoint) }
    /// As when the agent crashes.
    func dropConnections() { for c in doors.values.flatMap(\.all) { c.invalidate() } }

    private final class Remembering: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
        private let door: Door
        private let lock = NSLock()
        private var connections: [NSXPCConnection] = []
        var all: [NSXPCConnection] { lock.withLock { connections } }
        init(_ door: Door) { self.door = door }
        func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
            lock.withLock { connections.append(c) }
            return door.listener(l, shouldAcceptNewConnection: c)
        }
    }

    /// With a team, over the connection that the app makes. Only the way to the listener is ours.
    func transport(as program: Program = .app, build: String = Rig.build, patience: Double = 30, team: String? = nil) -> XPCTransport {
        let endpoint = listeners[program]!.endpoint
        return XPCTransport(build: build, patience: patience) {
            guard let team else { return NSXPCConnection(listenerEndpoint: endpoint) }
            return try XPCTransport.connection(as: program, team: team) { _ in NSXPCConnection(listenerEndpoint: endpoint) }
        }
    }
}

/// Most tests have only a name.
extension AppModel {
    func verifyBackup(_ file: URL, _ c: Credential) async throws -> Report { try await verifyBackup(.chosen(file), c) }
    func restore(_ file: URL, _ c: Credential, newPassword: String, settingAside: Bool = false) async throws {
        try await restore(.chosen(file), c, newPassword: newPassword, settingAside: settingAside)
    }
}

let password = "dummy-master-password-for-tests"
let other = "another-dummy-password-entirely"

@MainActor class RigCase: XCTestCase {
    var root: URL!
    var rig: Rig!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        SafariExtension.look = { $0(false) }
    }
    override func tearDown() async throws {
        rig?.engine.end()
        rig = nil
        try? FileManager.default.removeItem(at: root)
    }

    func newRig(promptLimit: Duration = .seconds(30), courier: Courier = Courier(), time: @escaping @Sendable () -> Date = { Date() }, own: OwnPasskeys? = nil) -> Rig {
        rig?.engine.end()
        rig = Rig(root, promptLimit: promptLimit, courier: courier, time: time, own: own)
        return rig
    }
    func opened(promptLimit: Duration = .seconds(30), courier: Courier = Courier()) async throws -> AppModel {
        let m = AppModel(newRig(promptLimit: promptLimit, courier: courier).transport())
        m.readingTime = .zero // nobody reads here
        await m.start()
        XCTAssertEqual(m.phase, .new)
        try await m.create(password: password)
        // As on any later day: Touch ID is there only after the password was typed once more.
        await m.locked()
        try await m.unlock(.password(password))
        XCTAssertEqual(m.phase, .open)
        return m
    }
    /// Puts a stored vault where one of this version was. Returns its file and a backup of it.
    func lay(_ kind: String) async throws -> (file: URL, backup: URL) {
        rig?.engine.end()
        try? FileManager.default.removeItem(at: root)
        let m = AppModel(newRig().transport())
        await m.start()
        try await m.create(password: password)
        rig.engine.end()
        rig = nil
        let from = URL(filePath: #filePath).appending(path: "../../../vectors/\(kind)").standardized
        let current = try String(contentsOf: root.appending(path: "vault/current"), encoding: .utf8)
        let place = root.appending(path: "vault/vaults/\(current)")
        for (name, to) in [("vault", "vault.db"), ("checkpoint", "checkpoint")] {
            try Data(contentsOf: from.appending(path: name)).write(to: place.appending(path: to))
        }
        return (place.appending(path: "vault.db"), from.appending(path: "backup"))
    }

    /// As when the vault was copied from another Mac.
    func loseTheNote() throws {
        let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
        for f in all where f.lastPathComponent == "checkpoint" { try FileManager.default.removeItem(at: f) }
    }
    func login(_ title: String, secret: String = "dummy-secret", site: String? = nil) -> Patch {
        var d = Draft()
        (d.title, d.username, d.secret) = (title, "me", secret)
        if let site { d.addresses = [.init(Site(url: site))] }
        return d.patch
    }
    @nonobjc func assertThrows(_ expected: Failure, _ note: String = "", line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("expected \(expected) \(note)", line: line)
        } catch { XCTAssertEqual(error as? Failure, expected, note, line: line) }
    }
    /// For news that comes on its own.
    @nonobjc func eventually(line: UInt = #line, _ yes: () -> Bool) async {
        for _ in 0..<3000 { // a busy Mac needs long
            if yes() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("never happened", line: line)
    }
}
