import AppKit
import GluonCore
import SwiftUI
import UniformTypeIdentifiers

private struct Frame<Content: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.bold())
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            content
        }
        .padding([.horizontal, .top])
        .frame(width: 500, alignment: .leading)
    }
}

private struct Done: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack {
            Label(text, systemImage: "checkmark.circle.fill").foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("閉じる") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding()
    }
}

/// Shows a new code once and has it typed back, so nobody relies on one they never wrote down.
private struct CodeOnPaper: View {
    let code: String
    @Binding var typed: String

    var body: some View {
        Text(code).font(.title3.monospaced()).textSelection(.disabled).padding(8).background(.quaternary, in: .rect(cornerRadius: 6))
        Text("紙に書いてください。画面の写真やメモアプリには残さないでください。").font(.callout)
        TextField("紙を見て入力", text: $typed).font(.body.monospaced()).textFieldStyle(.roundedBorder)
    }
}

struct RecoverySheet: View {
    let model: AppModel
    @State private var password = ""
    @State private var code: String?
    @State private var typed = ""
    @State private var done = false
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "復旧コードを作る", detail: "マスターパスワードを忘れたとき、このコードだけで開けます。パスワードと同じくらい大事に保管してください。前のコードは使えなくなります。") {
            if let code, !done {
                CodeOnPaper(code: code, typed: $typed)
            } else if !done {
                SecureField("今のマスターパスワード", text: $password).textFieldStyle(.roundedBorder)
            }
        }
        if done {
            Done(text: "登録しました")
        } else if code == nil {
            SheetButtons(attempt: attempt, action: "次へ", enabled: !password.isEmpty) {
                code = try await model.prepareRecovery(.password(password))
                password = ""
            }
        } else {
            SheetButtons(attempt: attempt, action: "登録", enabled: !typed.isEmpty) {
                try await model.confirmRecovery(typed: typed)
                (done, code, typed) = (true, nil, "")
            }
        }
    }
}

struct RotationSheet: View {
    let model: AppModel
    @State private var useCode = false
    @State private var current = ""
    @State private var code: String?
    @State private var typed = ""
    @State private var password = ""
    @State private var accepted = false
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "パスワードと鍵を入れ替える", detail: "パスワードか復旧コードが漏れたかもしれないときに使います。中身を新しい鍵で暗号化し直し、復旧コードも新しくします。") {
            if let code {
                CodeOnPaper(code: code, typed: $typed)
                Divider()
                NewPassword(model: model, password: $password, accepted: $accepted)
            } else {
                CredentialFields(useCode: $useCode, text: $current, password: "今のマスターパスワード")
            }
        }
        if code == nil {
            SheetButtons(attempt: attempt, action: "次へ", enabled: !current.isEmpty) {
                code = try await model.prepareRotation(useCode ? .recoveryCode(current) : .password(current))
                current = ""
            }
        } else {
            SheetButtons(attempt: attempt, action: "入れ替える", enabled: accepted && !typed.isEmpty) {
                try await model.rotate(typed: typed, newPassword: password)
            }
        }
    }
}

struct BackupSheet: View {
    let model: AppModel
    @State private var password = ""
    @State private var report: Report?
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "バックアップを作る", detail: "暗号化したまま1つのファイルにします。開くには、今のマスターパスワードか復旧コードが要ります。") {
            if report == nil { SecureField("今のマスターパスワード", text: $password).textFieldStyle(.roundedBorder) }
        }
        if let report {
            Done(text: "\(report.items)件を保存し、読み返して確かめました")
        } else {
            SheetButtons(attempt: attempt, action: "保存先を選ぶ…", enabled: !password.isEmpty) {
                let panel = NSSavePanel()
                let time = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
                panel.nameFieldStringValue = "Gluon-\(time).gluonbackup"
                guard await panel.begin() == .OK, let file = panel.url else { return }
                do {
                    report = try await model.backup(to: file, .password(password))
                } catch Failure.alreadyExists {
                    return attempt.error = "同じ名前のファイルがあります。上書きはしないので、別の名前にしてください"
                }
                password = ""
            }
        }
    }
}

/// Picks a file and what opens it.
private struct BackupSource: View {
    @Binding var file: URL?
    @Binding var useCode: Bool
    @Binding var text: String

    var body: some View {
        HStack {
            Text(file?.lastPathComponent ?? "ファイルを選んでください").lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("選ぶ…") { Task { if let chosen = await chooseFile() { file = chosen } } }
        }
        CredentialFields(useCode: $useCode, text: $text, password: "バックアップを作ったときのパスワード")
    }
}

/// Without blocking, so that the automatic lock goes on while the panel is open.
@MainActor private func chooseFile(_ types: [UTType] = []) async -> URL? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = types
    return await panel.begin() == .OK ? panel.url : nil
}

struct VerifySheet: View {
    let model: AppModel
    @State private var file: URL?
    @State private var useCode = false
    @State private var text = ""
    @State private var report: Report?
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "バックアップを確かめる", detail: "全部の項目を読めるか試します。今の保管庫は変わりません。") {
            if report == nil { BackupSource(file: $file, useCode: $useCode, text: $text) }
        }
        if let report {
            Done(text: "全\(report.items)件を読めました。\(report.freshness.message)")
        } else {
            SheetButtons(attempt: attempt, action: "確かめる", enabled: file != nil && !text.isEmpty) {
                guard let file else { return }
                report = try await model.verifyBackup(file, useCode ? .recoveryCode(text) : .password(text))
                text = ""
            }
        }
    }
}

struct RestoreSheet: View {
    let model: AppModel
    /// There is a vault already, which the owner gives up by doing this.
    var settingAside = false
    @State private var file: URL?
    @State private var useCode = false
    @State private var text = ""
    @State private var password = ""
    @State private var accepted = false
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "バックアップから復元", detail: "新しい鍵の、新しい保管庫として作ります。前の復旧コードは、この保管庫では使えません。復元した後に、新しく作ってください。") {
            BackupSource(file: $file, useCode: $useCode, text: $text)
            Divider()
            NewPassword(model: model, password: $password, accepted: $accepted)
            if settingAside { Text(setAsideNote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        }
        SheetButtons(attempt: attempt, action: "復元", enabled: file != nil && !text.isEmpty && accepted) {
            guard let file else { return }
            try await model.restore(file, useCode ? .recoveryCode(text) : .password(text), newPassword: password, settingAside: settingAside)
        }
    }
}

private let setAsideNote = "今の保管庫は使わなくなり、アプリからは開けなくなります。ファイルは消しません。"

/// For an owner with neither the password, nor the code, nor a backup.
struct StartOverSheet: View {
    let model: AppModel
    @State private var password = ""
    @State private var accepted = false
    @State private var understood = false
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "空の保管庫で新しく始める", detail: "今までの項目は、新しい保管庫には入りません。" + setAsideNote) {
            NewPassword(model: model, password: $password, accepted: $accepted)
            Toggle("今までの項目が入らないことを確認しました", isOn: $understood)
        }
        SheetButtons(attempt: attempt, action: "新しく始める", enabled: accepted && understood) {
            try await model.create(password: password, startingOver: true)
        }
    }
}

struct ImportSheet: View {
    let model: AppModel
    @State private var preview: ImportPreview?
    @State private var request = UUID()
    @State private var done = false
    @State private var attempt = Attempt()

    var body: some View {
        Frame(title: "1Passwordから取り込む", detail: "1Passwordで書き出した .1pux ファイルを選んでください。書き出したファイルは暗号化されていないので、取り込んだ後に必ず消してください。") {
            if let preview {
                Text("取り込める項目: \(preview.items)件").font(.headline)
                if preview.archived > 0 { Text("うちアーカイブ済み: \(preview.archived)件（これも取り込みます）") }
                ForEach(preview.left, id: \.self) { Text("・\($0)").font(.callout) }
            }
        }
        if done {
            Done(text: "取り込みました")
        } else if let preview {
            SheetButtons(attempt: attempt, action: "\(preview.items)件を取り込む", enabled: preview.items > 0) {
                try await model.commitImport(request: request)
                done = true
            }
        } else {
            SheetButtons(attempt: attempt, action: "ファイルを選ぶ…") {
                guard let file = await chooseFile([UTType(filenameExtension: "1pux") ?? .data]) else { return }
                preview = try await model.previewImport(file)
            }
        }
    }
}
