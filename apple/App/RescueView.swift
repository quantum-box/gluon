import GluonCore
import SwiftUI

/// The ways out when the vault does not open: move its contents to a new one, restore, or start over.
/// Whoever shows this must replace it on every lock, because it holds what the owner typed.
struct RescueView: View {
    let model: AppModel
    @State private var vaults: [Rescuable]?
    @State private var chosen: Data?
    @State private var useCode = false
    @State private var text = ""
    @State private var found: Found?
    @State private var password = ""
    @State private var accepted = false
    @State private var sheet: Way?
    @State private var attempt = Attempt()

    private enum Way: String, Identifiable {
        case restore, startOver
        var id: Self { self }
    }

    private var credential: Credential { useCode ? .recoveryCode(text) : .password(text) }
    private var vault: Rescuable? { vaults?.first { $0.id == chosen } }
    /// Otherwise the vault is fine as far as anyone knows, and only the password is missing.
    private var stopped: Bool { model.phase == .needsRescue || model.refused != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let found, let vault { confirm(found, vault) } else { choose }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 480)
        .sheet(item: $sheet) { way in
            Group {
                switch way {
                case .restore: RestoreSheet(model: model, settingAside: true)
                case .startOver: StartOverSheet(model: model)
                }
            }
            .unrecorded()
        }
        .task {
            guard stopped else { return }
            attempt {
                let all = try await model.rescuable()
                (vaults, chosen) = (all, all.first?.id)
            }
        }
    }

    @ViewBuilder private var choose: some View {
        if !stopped {
            Label("保管庫を開けないとき", systemImage: "questionmark.circle").font(.title2.bold())
            Text("パスワードを忘れたときは、復旧コードで開けます。前の画面の「復旧コードを使う」を押してください。どちらもなければ、下の方法があります。").foregroundStyle(.secondary)
        } else if vaults?.isEmpty == true {
            Label("保管庫のファイルが見つかりません", systemImage: "exclamationmark.shield").font(.title2.bold())
            Text("消されたか、別の場所へ移された可能性があります。バックアップがあれば、そこから復元できます。").foregroundStyle(.secondary)
        } else {
            Label("保管庫を止めています", systemImage: "exclamationmark.shield").font(.title2.bold())
            Text("前に見た状態と違うか、ファイルか控えが壊れているか、見つかりません。差し替えられた可能性もあるため、そのままでは使いません。").foregroundStyle(.secondary)
        }
        if let vaults, !vaults.isEmpty {
            if vaults.count > 1 {
                Picker("保管庫", selection: $chosen) {
                    ForEach(vaults) { v in
                        Text("最後の変更: \(v.changed.formatted(date: .numeric, time: .shortened))\(v.inUse ? "（使っていたもの）" : "")").tag(Data?.some(v.id))
                    }
                }
            }
            CredentialFields(useCode: $useCode, text: $text)
            Button("中身を調べる") {
                attempt {
                    guard let vault else { return }
                    found = try await model.examine(vault, credential)
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(text.isEmpty || attempt.running)
        }
        AttemptStatus(attempt: attempt)
        Divider()
        HStack {
            Button("バックアップから復元…") { sheet = .restore }
            Button("新しく始める…") { sheet = .startOver }
            Spacer()
            if stopped { Button("もう一度確かめる") { Task { await model.start() } } }
        }
        .disabled(attempt.running)
    }

    @ViewBuilder private func confirm(_ found: Found, _ vault: Rescuable) -> some View {
        Label("新しい保管庫に移す", systemImage: "arrow.right.square").font(.title2.bold())
        Text("\(found.items)件を読めました。変更の回数は\(found.changes)回です。").font(.headline)
        if found.lost > 0 {
            Text("ほかに\(found.lost)件は壊れていて読めません。その\(found.lost)件は、新しい保管庫には入りません。").foregroundStyle(.red)
        }
        Text("これが最新かどうかは確認できません。パスワードを変えた後なのに古い方で開いたなら、これは昔の保管庫です。").foregroundStyle(.orange)
        Text("元の保管庫は消しません。前の復旧コードは、新しい保管庫では使えません。")
        NewPassword(model: model, password: $password, accepted: $accepted)
        AttemptStatus(attempt: attempt)
        HStack {
            Button("やめる") { model.lock() }
            Spacer()
            Button("新しい保管庫に移す") { attempt { try await model.rescue(vault, credential, newPassword: password) } }
                .disabled(!accepted || attempt.running)
        }
    }
}
