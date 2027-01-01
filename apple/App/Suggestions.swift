import AppKit
import AuthenticationServices
import GluonCore
import Observation

/// Where macOS keeps what it suggests under login fields.
protocol SuggestionStore: Sendable {
    /// False while Gluon is off in the settings of the Mac. It cannot be changed then. That macOS also empties it is not known.
    func isEnabled() async -> Bool
    func replace(with all: [Suggestion]) async throws
    func removeAll() async throws
}

/// The only code that gives macOS names. check.sh refuses any other program with this store in it.
struct MacSuggestions: SuggestionStore {
    private var store: ASCredentialIdentityStore { .shared }
    func isEnabled() async -> Bool { await store.state().isEnabled }
    func replace(with all: [Suggestion]) async throws { try await store.replaceCredentialIdentities(all.map(Self.identity)) }
    func removeAll() async throws { try await store.removeAllCredentialIdentities() }

    static func identity(_ s: Suggestion) -> any ASCredentialIdentity {
        let (record, user) = (Record(s.item).text, s.user.isBlank ? L("No user name") : s.user)
        let site = ASCredentialServiceIdentifier(identifier: s.site, type: .URL)
        return switch s.kind {
        case .password: ASPasswordCredentialIdentity(serviceIdentifier: site, user: user, recordIdentifier: record)
        case .code: ASOneTimeCodeCredentialIdentity(serviceIdentifier: site, label: user, recordIdentifier: record)
        case .passkey(let credential, let handle):
            ASPasskeyCredentialIdentity(relyingPartyIdentifier: s.site, userName: user, credentialID: credential, userHandle: handle, recordIdentifier: record)
        }
    }
}

/// Keeps the suggestions of macOS as the vault is, or keeps them empty. All of them are written anew each
/// time, so nothing that went from the vault can stay. While the vault is locked nobody can compare them.
@MainActor @Observable
final class Suggestions {
    static let key = "suggestNames"
    private(set) var on: Bool
    private(set) var problem: String?
    /// Why what the owner chose has no effect yet.
    private(set) var note: String?

    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let store: any SuggestionStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let pause: @Sendable () async -> Void
    @ObservationIgnored private var following = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private(set) var running: Task<Void, Never>?

    init(
        _ model: AppModel, _ store: any SuggestionStore = MacSuggestions(), defaults: UserDefaults = .standard,
        pause: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
    ) {
        (self.model, self.store, self.defaults, self.pause) = (model, store, defaults, pause)
        on = defaults.object(forKey: Self.key) as? Bool ?? true
    }

    func set(_ new: Bool) {
        on = new
        defaults.set(new, forKey: Self.key)
        update()
    }

    /// From now on, also without a window. Coming back to Gluon may mean that it was turned on in the settings of the Mac.
    func follow() {
        guard !following else { return }
        following = true
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        watch()
        update()
    }
    private func watch() {
        withObservationTracking { _ = (model.phase, model.items, model.quiet) } onChange: { [weak self] in
            Task { @MainActor in
                self?.watch()
                self?.update()
            }
        }
    }

    /// One at a time. What changes meanwhile is dealt with right after.
    func update() {
        again = true
        guard running == nil else { return }
        running = Task {
            while again {
                again = false
                await once()
            }
            running = nil
        }
    }

    private func once() async {
        guard await store.isEnabled() else {
            note = on ? nil : L("While Gluon is off in the settings of macOS, what was given before cannot be deleted, even if it is still there. After you turn it on again, open Gluon. It is deleted then")
            return problem = nil
        }
        note = on && model.phase == .locked ? L("The suggestions are renewed when you next unlock the vault") : nil
        let store = store
        if !on || model.phase == .new {
            await attempt(L("The sites and user names given to macOS could not be deleted yet. When you open Gluon again, it tries once more")) { try await store.removeAll() }
        } else if model.phase == .open, let all = try? await model.suggestions(), !again {
            await attempt(L("The sites and user names could not be given to macOS. When you open Gluon again, it tries once more")) { try await store.replace(with: all) }
        }
    }
    /// The store may be busy. Something newer to do goes first.
    private func attempt(_ failed: String, _ work: () async throws -> Void) async {
        for left in (0..<5).reversed() {
            do {
                try await work()
                return problem = nil
            } catch {
                if again { return }
                if left > 0 { await pause() } else { problem = failed }
            }
        }
    }
}
