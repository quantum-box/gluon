//! `vlt-dev`: opens vault files directly, for development and tests. Dummy secrets only. The command that
//! asks the running Gluon is `vlt`, in apple/CLI, and has no vault code.

use std::io::{BufRead, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use vault_crypto::{Key, OsEntropy, RecoverySecret, random};
use vault_import::{Import, ImportError, Left};
use vault_format::{Freshness, ItemKind, ItemPayload};
use vault_platform::{CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, Report, Session, Status, Vault, create, restore, verify_backup};
use vault_store::{Store, create_folder};
use vault_types::*;
use zeroize::Zeroizing;

const USAGE: &str = "\
開発用の道具です。Gluonの保管庫には使えません。Gluonに頼むコマンドはvltです。
使い方（ダミーの秘密だけを入れてください）:
  vlt-dev --dir <フォルダ> init                    保管庫を作る
  vlt-dev --dir <フォルダ> add <名前> [ユーザー名]  秘密を1件保存する
  vlt-dev --dir <フォルダ> list                    名前の一覧
  vlt-dev --dir <フォルダ> show <名前>             秘密を表示する
  vlt-dev --dir <フォルダ> edit <名前>             秘密を新しいものに変える
  vlt-dev --dir <フォルダ> remove <名前>           1件消す。前に作ったバックアップには残る
  vlt-dev --dir <フォルダ> import <ファイル>       ほかのアプリの書き出し（.1pux か .csv）を取り込む
  vlt-dev --dir <フォルダ> recovery                復旧コード（合鍵）を作る。前のコードは使えなくなる
  vlt-dev --dir <フォルダ> rotate                  鍵を全部替える（パスワードや復旧コードが漏れたとき）
  vlt-dev --dir <フォルダ> rotate-cancel           途中で止まった入れ替えを取りやめる
  vlt-dev --dir <フォルダ> backup <ファイル>       バックアップを作り、全件開けることを確かめる
  vlt-dev --dir <フォルダ> verify <ファイル>       バックアップを今の保管庫と見比べる
  vlt-dev --dir <新しいフォルダ> restore <ファイル>  バックアップから新しい保管庫を作る

--recovery を付けると、パスワードの代わりに復旧コードで開けます。
パスワードと秘密は画面で聞きます。--stdin を付けると標準入力から1行ずつ読みます。";

const INTERRUPTED: &str = "\
注意: 鍵の入れ替えが終わっていません。古い鍵の保管庫が開いています。
途中で止まったか、だれかが古い保管庫に戻しました。
rotate でやり直してください。やめる場合は rotate-cancel を使います。それまでは保存できません。";

const UNCONFIRMED: &str = "\
注意: 控えを更新できません。ディスクの空きなどを確かめ、もう一度 list を実行してください。
鍵を入れ替えている途中なら、まだ終わっていません。それまでは保存できません。";

const REPLACED: &str = "\
鍵の入れ替えが完了しました。この保管庫は、古いパスワードと復旧コードでは開けません。
1. 前に作ったバックアップは、古いパスワードで開けるままです。新しく作り直してから消してください。
   名前の最後が .vlt-partial のファイルが残っていれば、それも消してください。
2. 漏れた可能性がある秘密は、それぞれのサービスでも変更してください。";

const UNCLEAR: &str = "\
鍵の入れ替えを終えられませんでした。中身は失われていません。
まず新しいパスワードで list を実行してください。開けなければ、今までのパスワードが有効です。
どちらか分かるまで、古い復旧コードも新しい復旧コードも捨てないでください。";

const UNKNOWN: &str = "\
結果が分かりません。保存できたかもしれません。list で確かめてください。
復旧コードを作っていた場合は、前のコードも新しいコードも、まだ捨てないでください。";

enum Failure {
    Unfinished,
    /// A replacement was under way, so the other password may be the valid one.
    OtherPassword,
    Usage,
    Input,
    SeveralMatches,
    Import(ImportError),
    Vault(VaultError),
}
impl From<VaultError> for Failure {
    fn from(e: VaultError) -> Self {
        Self::Vault(e)
    }
}

/// What the user proves themselves with. Kept only for the length of one command.
enum Secret {
    Password(Zeroizing<String>),
    Code(Key<RecoverySecret>),
}

impl Secret {
    fn ask(stdin: bool, recovery: bool, password_prompt: &str) -> Result<Self, Failure> {
        if recovery {
            return ask_code("復旧コード: ").map(Self::Code);
        }
        ask(stdin, password_prompt).map(Self::Password)
    }

    fn credential(&self) -> Credential<'_> {
        match self {
            Self::Password(p) => Credential::Password(p.as_bytes()),
            Self::Code(c) => Credential::Recovery(c),
        }
    }
}

/// Shown while typing: 58 characters copied from paper cannot be entered blind.
fn ask_code(prompt: &str) -> Result<Key<RecoverySecret>, Failure> {
    eprint!("{prompt}");
    let line = ask(true, "")?;
    Ok(Key::from_code(&line)?)
}

fn new_password(stdin: bool) -> Result<Zeroizing<String>, Failure> {
    let password = ask(stdin, "新しいマスターパスワード: ")?;
    if !stdin && password != ask(stdin, "もう一度: ")? {
        return Err(Failure::Input);
    }
    Ok(password)
}

fn describe_left(what: Left) -> &'static str {
    match what {
        Left::File => "取り込めなかったファイル・添付",
        Left::OldPassword => "取り込めなかった古いパスワードの履歴",
        Left::CodeAsField => "読めなかったワンタイムコードの設定（追加の欄に残しました）",
        Left::ExtraCode => "2つ目以降のワンタイムコード（追加の欄に残しました）",
        Left::UnknownField => "取り込めなかった種類の欄",
        Left::Tag => "取り込めなかったタグ・お気に入り",
        Left::ItemTooLarge => "大きすぎて取り込めなかった項目",
        Left::UnreadableItem => "読めなかった項目",
    }
}

fn describe(r: &Report) {
    println!("{}件すべてを開けました", r.items);
    println!(
        "{}",
        match r.freshness {
            Freshness::MatchesKnown => "この保管庫の最新の状態と同じです",
            Freshness::DiffersFromKnown => "注意: この保管庫の最新の状態とは違います。古い可能性があります",
            Freshness::Unknown => "注意: 最新かどうかは分かりません",
        }
    );
}

/// Never taken from arguments: those are visible to other processes and shell history.
fn ask(stdin: bool, prompt: &str) -> Result<Zeroizing<String>, Failure> {
    if stdin {
        let mut line = Zeroizing::new(String::with_capacity(4096));
        std::io::stdin().lock().read_line(&mut line).map_err(|_| Failure::Input)?;
        if line.pop() != Some('\n') {
            return Err(Failure::Input);
        }
        return Ok(line);
    }
    rpassword::prompt_password(prompt).map(Zeroizing::new).map_err(|_| Failure::Input)
}

fn find(v: &Vault<Store, FileCheckpoint>, s: &Session, title: &str) -> Result<Vec<(ItemId, RevisionId, ItemPayload)>, Failure> {
    let mut found = Vec::new();
    for id in v.items(s)? {
        let (revision, p) = v.read(s, id)?;
        if p.title == title {
            found.push((id, revision, p));
        }
    }
    Ok(found)
}

fn run() -> Result<(), Failure> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let stdin = args.iter().position(|a| a == "--stdin").map(|i| args.remove(i)).is_some();
    let recovery = args.iter().position(|a| a == "--recovery").map(|i| args.remove(i)).is_some();
    let at = args.iter().position(|a| a == "--dir").filter(|i| i + 1 < args.len()).ok_or(Failure::Usage)?;
    let dir = PathBuf::from(args.drain(at..at + 2).nth(1).ok_or(Failure::Usage)?);
    let (db, checkpoint) = (dir.join("vault.db"), dir.join("checkpoint"));
    let args: Vec<&str> = args.iter().map(String::as_str).collect();

    if args == ["init"] {
        let password = new_password(stdin)?;
        create_folder(&dir)?;
        create(&db, &mut FileCheckpoint::new(checkpoint), password.as_bytes(), &OsEntropy)?;
        println!("保管庫を作りました（ロック中）");
        return Ok(());
    }
    if let ["restore", file] = args[..] {
        let secret = Secret::ask(stdin, recovery, "バックアップのマスターパスワード: ")?;
        let password = new_password(stdin)?;
        create_folder(&dir)?;
        let note = &mut FileCheckpoint::new(checkpoint);
        let r = restore(file.as_ref(), secret.credential(), None, &db, note, password.as_bytes(), &OsEntropy)?;
        describe(&r);
        println!("新しい保管庫に復元しました（ロック中）。復旧コードは作り直してください");
        return Ok(());
    }
    if let ["verify", file] = args[..] {
        let known = FileCheckpoint::new(checkpoint).load()?.ok_or(VaultError::AnchorMissing)?;
        let secret = Secret::ask(stdin, recovery, "マスターパスワード: ")?;
        describe(&verify_backup(file.as_ref(), secret.credential(), Some(&known))?);
        return Ok(());
    }
    if !matches!(args[..], ["add", _] | ["add", _, _] | ["list" | "recovery" | "rotate" | "rotate-cancel"] | ["show" | "edit" | "remove" | "import" | "backup", _]) {
        return Err(Failure::Usage);
    }

    // Read before the vault is opened, so a broken file never meets the keys.
    let import = match args[..] {
        ["import", file] => Some(vault_import::read(std::fs::File::open(file).map_err(|_| Failure::Input)?).map_err(Failure::Import)?),
        _ => None,
    };
    let mut v = Vault::load(&db, FileCheckpoint::new(checkpoint), Box::new(OsEntropy))?;
    let secret = Secret::ask(stdin, recovery, "マスターパスワード: ")?;
    let s = v.unlock(secret.credential()).map_err(|e| {
        let replacing = || FileCheckpoint::new(dir.join("checkpoint")).load().is_ok_and(|c| c.is_some_and(|c| c.next.is_some()));
        if e == VaultError::UnlockFailed && replacing() { Failure::OtherPassword } else { e.into() }
    })?;
    let status = v.status(&s)?;
    match status {
        Status::Interrupted if !args[0].starts_with("rotate") => eprintln!("{INTERRUPTED}"),
        Status::Unconfirmed => eprintln!("{UNCONFIRMED}"),
        Status::Replaced => eprintln!("{REPLACED}"),
        _ => {}
    }
    match args[..] {
        ["add", title, ..] => {
            if !find(&v, &s, title)?.is_empty() {
                return Err(VaultError::AlreadyExists.into());
            }
            let mut p = ItemPayload::new(ItemKind::Login, title);
            p.username = args.get(2).copied().unwrap_or_default().into();
            p.secret.push_str(&ask(stdin, "保存する秘密（ダミー）: ")?);
            let saved = v.put(&s, RequestId(random(&OsEntropy)?), ItemId(random(&OsEntropy)?), None, &p)?;
            println!("{}", if saved.anchored { "保存しました" } else { "保存しましたが、控えの更新が残っています" });
        }
        ["import", _] => {
            let Import { items, left, archived, rows, files } = import.ok_or(Failure::Input)?;
            v.add_all(&s, RequestId(random(&OsEntropy)?), &items)?;
            println!("{}件を取り込みました（うちアーカイブ済み {archived}件）", items.len());
            for (what, n) in left {
                println!("- {}: {n}件", describe_left(what));
            }
            if !files.is_empty() {
                println!("- 添付ファイルは、このコマンドでは取り込みません: {}件", files.len());
            }
            if !rows.is_empty() {
                println!("- 取り込めなかった行: {}", rows.iter().map(usize::to_string).collect::<Vec<_>>().join(", "));
            }
            println!("書き出したファイルは暗号化されていません。中身を確かめたら、ご自分で消してください");
        }
        ["edit" | "remove", title] => {
            let mut found = find(&v, &s, title)?;
            let (id, base, mut p) = found.pop().ok_or(VaultError::NotFound)?;
            if !found.is_empty() {
                return Err(Failure::SeveralMatches); // changing the wrong one could not be undone
            }
            let request = RequestId(random(&OsEntropy)?);
            let (saved, done) = if args[0] == "edit" {
                p.secret = std::mem::take(&mut *ask(stdin, "新しい秘密（ダミー）: ")?);
                (v.put(&s, request, id, Some(base), &p)?, "変えました")
            } else {
                (v.delete(&s, request, id, base)?, "消しました")
            };
            println!("{done}{}", if saved.anchored { "" } else { "が、控えの更新が残っています" });
        }
        ["show", title] => match &find(&v, &s, title)?[..] {
            [] => return Err(VaultError::NotFound.into()),
            [(_, _, p), ..] => {
                let mut out = std::io::stdout().lock();
                out.write_all(p.secret.as_bytes()).and_then(|()| out.write_all(b"\n")).map_err(|_| Failure::Input)?;
            }
        },
        ["recovery"] => {
            let (new, code) = v.prepare_recovery(&s, secret.credential())?;
            println!("復旧コードです。紙に書き、パスワードとは別の場所に保管してください");
            let mut out = std::io::stdout().lock();
            out.write_all(code.as_bytes()).and_then(|()| out.write_all(b"\n")).map_err(|_| Failure::Input)?;
            drop(code);
            let typed = ask_code("書いた紙を見て打ち直してください: ")?;
            let anchored = v.confirm_recovery(&s, &new, &typed)?;
            println!("{}", if anchored { "登録しました" } else { "登録しましたが、控えの更新が残っています" });
        }
        ["rotate"] => {
            let (new, code) = v.prepare_rotation(&s, secret.credential())?;
            println!("新しい復旧コードです。紙に書いてください。完了と出るまで、古いコードも捨てないでください");
            let mut out = std::io::stdout().lock();
            out.write_all(code.as_bytes()).and_then(|()| out.write_all(b"\n")).map_err(|_| Failure::Input)?;
            drop(code);
            let typed = ask_code("書いた紙を見て打ち直してください: ")?;
            println!("次に、今までと違うマスターパスワードを決めてください");
            let password = new_password(stdin)?;
            match v.rotate(&s, new, &typed, password.as_bytes()) {
                Ok(true) => {
                    println!("{REPLACED}");
                    return Ok(());
                }
                Ok(false) => {
                    eprintln!("まだ終わっていません。新しいパスワードで、すぐに list を実行してください");
                    return Err(Failure::Unfinished);
                }
                // Refused before anything was built.
                Err(e @ (VaultError::PasswordReused | VaultError::CodeMistyped | VaultError::AnchorPending | VaultError::ResourceLimit)) => {
                    return Err(e.into());
                }
                Err(e) => {
                    eprintln!("{UNCLEAR}\n（{e}）");
                    return Err(Failure::Unfinished);
                }
            }
        }
        ["rotate-cancel"] => {
            let was = status == Status::Interrupted;
            v.cancel_rotation(&s)?;
            println!("{}", if was { "取りやめました。今までの鍵を使い続けます" } else { "止まっている入れ替えはありません" });
        }
        ["backup", file] => {
            describe(&v.backup(&s, file.as_ref(), secret.credential())?);
            println!("バックアップを作りました");
        }
        _ => {
            for id in v.items(&s)? {
                println!("{}", v.read(&s, id)?.1.title);
            }
        }
    }
    // The command itself may have brought the checkpoint up to date, or failed to.
    let now = match v.status(&s) {
        Err(VaultError::SessionExpired) => Status::Normal, // cancelling ends the session
        now => now?,
    };
    if status == Status::Unconfirmed && now == Status::Replaced {
        println!("{REPLACED}");
    }
    v.lock()?;
    if now == Status::Unconfirmed { Err(Failure::Unfinished) } else { Ok(()) }
}

fn main() -> ExitCode {
    let message = match run() {
        Ok(()) => return ExitCode::SUCCESS,
        Err(Failure::Unfinished) => return ExitCode::FAILURE,
        Err(Failure::OtherPassword) => {
            "開けません。鍵の入れ替えの途中です。新しいパスワードと今までのパスワードの、もう一方を試してください"
        }
        Err(Failure::Usage) => USAGE,
        Err(Failure::Input) => "入力を読めないか、2回の入力が一致しません",
        Err(Failure::Import(ImportError::NotAnExport)) => "ほかのアプリの書き出しファイル（.1pux か .csv）として読めません。何も変えていません",
        Err(Failure::Import(ImportError::TooLarge)) => "ファイルが大きすぎます。何も変えていません",
        Err(Failure::SeveralMatches) => "同じ名前のものが2件以上あります。何も変えていません",
        Err(Failure::Vault(e)) => match e {
            VaultError::UnlockFailed => "開けません。パスワードが違うか、保管庫が壊れています",
            VaultError::CodeMistyped => "復旧コードの打ち間違いです。何も変えていません",
            VaultError::RotationInterrupted => "保存していません",
            VaultError::PasswordReused => "今までと同じパスワードです。違うものにしてください。何も変えていません",
            VaultError::RecoveryNotConfigured => "復旧コードは登録されていません",
            VaultError::RollbackRejected => "止めました。保管庫が、前に見たものより古い状態に戻っています",
            VaultError::IntegrityFailure => "止めました。保管庫の中身が書き換えられているか、壊れています",
            VaultError::AnchorMissing => "止めました。最新かどうかを確かめる控えがありません",
            VaultError::AlreadyExists => "同じものがもうあります",
            VaultError::NotFound => "見つかりません",
            VaultError::Indeterminate => UNKNOWN,
            VaultError::CheckpointUnavailable => "今は控えを読み書きできません。保管庫に問題はありません。少し待ってからやり直してください",
            VaultError::TrialFormat => "試作版で作った、ダミー用の保管庫です。今の版では開けません。何も変えていません",
            VaultError::UnsupportedFormat => "新しい版で作ったものです。この版では開けません。何も変えていません",
            VaultError::Busy => "ほかの処理が保管庫を使っています",
            e => {
                eprintln!("失敗しました: {e}");
                return ExitCode::FAILURE;
            }
        },
    };
    eprintln!("{message}");
    ExitCode::FAILURE
}
