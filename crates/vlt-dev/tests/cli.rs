//! Each command is its own process, so every step here is also a restart.

use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Command, Output, Stdio};

const PASSWORD: &str = "CANARY-master-7f3a";
const SECRET: &str = "CANARY-secret-91bd";
const TITLE: &str = "CANARY-title-c2e8";
const USER: &str = "CANARY-user-55d0";

fn vlt(dir: &Path, args: &[&str], input: &[&str]) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_vlt-dev"))
        .args(["--stdin", "--dir"]).arg(dir).args(args)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped())
        .spawn().unwrap();
    child.stdin.take().unwrap().write_all((input.join("\n") + "\n").as_bytes()).unwrap();
    child.wait_with_output().unwrap()
}

fn assert_clean(what: &str, bytes: &[u8]) {
    for canary in [PASSWORD, SECRET, TITLE, USER] {
        // The distinctive tail is enough: a partial leak counts.
        let tail = &canary.as_bytes()[7..];
        let utf16: Vec<u8> = tail.iter().flat_map(|b| [*b, 0]).collect();
        for needle in [tail, &utf16] {
            assert!(!bytes.windows(needle.len()).any(|w| w == needle), "{canary} found in {what}");
        }
    }
}

#[test]
fn save_lock_restart_unlock_without_leaving_plaintext() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    let mut quiet = vec![vlt(&dir, &["init"], &[PASSWORD]), vlt(&dir, &["add", TITLE, USER], &[PASSWORD, SECRET])];
    assert!(quiet.iter().all(|o| o.status.success()));

    let shown = vlt(&dir, &["show", TITLE], &[PASSWORD]);
    assert!(shown.status.success());
    assert_eq!(shown.stdout, format!("{SECRET}\n").as_bytes());
    assert_clean("show stderr", &shown.stderr);
    // The scan itself must be able to find a leak.
    assert!(std::panic::catch_unwind(|| assert_clean("show stdout", &shown.stdout)).is_err());

    let refused = vlt(&dir, &["show", TITLE], &["CANARY-wrong"]);
    assert!(!refused.status.success() && refused.stdout.is_empty());
    quiet.push(refused);
    for o in &quiet {
        assert_clean("stdout", &o.stdout);
        assert_clean("stderr", &o.stderr);
    }

    let mut files: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).collect();
    files.retain(|f| std::fs::metadata(f).unwrap().len() > 0); // the lock and SQLite's emptied journal
    assert_eq!(files.len(), 2, "unexpected leftover files: {files:?}");
    for f in files {
        assert_clean(&f.display().to_string(), &std::fs::read(&f).unwrap());
    }
}

fn recovery(dir: &Path, retype: impl Fn(&str) -> String) -> (bool, String) {
    with_code(dir, "recovery", retype, &[])
}

/// Runs `command` and types back whatever `retype` makes of the displayed code, then `rest`.
fn with_code(dir: &Path, command: &str, retype: impl Fn(&str) -> String, rest: &[&str]) -> (bool, String) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_vlt-dev"))
        .args(["--stdin", "--dir"]).arg(dir).arg(command)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null())
        .spawn().unwrap();
    let mut stdin = child.stdin.take().unwrap();
    writeln!(stdin, "{PASSWORD}").unwrap();
    let mut out = BufReader::new(child.stdout.take().unwrap()).lines().map(|l| l.unwrap());
    let code = out.by_ref().find(|l| l.starts_with("VLT1-")).unwrap();
    writeln!(stdin, "{}", retype(&code)).unwrap();
    for line in rest {
        writeln!(stdin, "{line}").unwrap();
    }
    out.for_each(drop);
    (child.wait().unwrap().success(), code)
}

#[test]
fn forgetting_the_password_is_survivable() {
    let tmp = tempfile::tempdir().unwrap();
    let (dir, new, file) = (tmp.path().join("v"), tmp.path().join("new"), tmp.path().join("backup"));
    let file_arg = file.to_str().unwrap();
    assert!(vlt(&dir, &["init"], &[PASSWORD]).status.success());
    assert!(vlt(&dir, &["add", TITLE, USER], &[PASSWORD, SECRET]).status.success());

    // A slip while typing it back registers nothing.
    let (ok, unregistered) = recovery(&dir, |c| c.replacen('-', "-7", 1));
    assert!(!ok);
    assert!(!vlt(&dir, &["--recovery", "list"], &[&unregistered]).status.success());
    let (ok, code) = recovery(&dir, |c| c.to_lowercase().replace('0', "o"));
    assert!(ok);
    assert_eq!(vlt(&dir, &["--recovery", "show", TITLE], &[&code]).stdout, format!("{SECRET}\n").as_bytes());

    let made = vlt(&dir, &["backup", file_arg], &[PASSWORD]);
    assert!(made.status.success());
    assert_clean("backup output", &[made.stdout, made.stderr].concat());
    assert!(vlt(&dir, &["verify", file_arg], &[PASSWORD]).status.success());

    // Everything but the backup and the paper is gone.
    std::fs::remove_dir_all(&dir).unwrap();
    let restored = vlt(&new, &["--recovery", "restore", file_arg], &[&code, "another dummy"]);
    assert!(restored.status.success());
    assert_eq!(vlt(&new, &["show", TITLE], &["another dummy"]).stdout, format!("{SECRET}\n").as_bytes());

    let secret_part = &code.as_bytes()[5..16];
    for f in [file, new.join("vault.db"), new.join("checkpoint")] {
        let bytes = std::fs::read(&f).unwrap();
        assert_clean(&f.display().to_string(), &bytes);
        assert!(!bytes.windows(secret_part.len()).any(|w| w == secret_part));
    }
}

#[test]
fn replacing_the_keys_shuts_out_the_old_password_and_code() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    assert!(vlt(&dir, &["init"], &[PASSWORD]).status.success());
    assert!(vlt(&dir, &["add", TITLE, USER], &[PASSWORD, SECRET]).status.success());
    let (_, old_code) = recovery(&dir, str::to_string);
    assert!(!with_code(&dir, "rotate", str::to_string, &[PASSWORD]).0, "the same password must be refused");
    assert!(vlt(&dir, &["list"], &[PASSWORD]).status.success());

    let (ok, code) = with_code(&dir, "rotate", str::to_string, &["another dummy"]);
    assert!(ok);
    assert!(!vlt(&dir, &["list"], &[PASSWORD]).status.success());
    assert!(!vlt(&dir, &["--recovery", "list"], &[&old_code]).status.success());
    for shown in [vlt(&dir, &["show", TITLE], &["another dummy"]), vlt(&dir, &["--recovery", "show", TITLE], &[&code])] {
        assert_eq!(shown.stdout, format!("{SECRET}\n").as_bytes());
        assert!(shown.stderr.is_empty() || !String::from_utf8_lossy(&shown.stderr).contains("rotate"));
    }
    assert!(vlt(&dir, &["rotate-cancel"], &["another dummy"]).status.success());
    for f in std::fs::read_dir(&dir).unwrap() {
        let f = f.unwrap().path();
        assert_clean(&f.display().to_string(), &std::fs::read(&f).unwrap());
    }
}

#[test]
fn every_outcome_of_replacing_the_keys_is_explained() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    assert!(vlt(&dir, &["init"], &[PASSWORD]).status.success());
    assert!(vlt(&dir, &["add", TITLE, USER], &[PASSWORD, SECRET]).status.success());
    let (db, note) = (dir.join("vault.db"), dir.join("checkpoint"));
    let (old_db, old_note) = (std::fs::read(&db).unwrap(), std::fs::read(&note).unwrap());
    let says = |o: &Output, what: &str| {
        let text = String::from_utf8([o.stdout.clone(), o.stderr.clone()].concat()).unwrap();
        assert!(text.contains(what), "expected {what:?} in:\n{text}");
    };

    // The checkpoint cannot be written at all: nothing is replaced, and the owner knows what to try.
    std::fs::create_dir(dir.join("checkpoint.note-kept-in-a-file")).unwrap();
    assert!(!with_code(&dir, "rotate", str::to_string, &["another dummy"]).0);
    let o = vlt(&dir, &["list"], &[PASSWORD]);
    assert!(o.status.success() && o.stderr.is_empty(), "the old vault is untouched");
    std::fs::remove_dir(dir.join("checkpoint.note-kept-in-a-file")).unwrap();

    // Swapped but not confirmed, made from the two halves of a finished replacement.
    assert!(with_code(&dir, "rotate", str::to_string, &["another dummy"]).0);
    let announced = announce(&old_note, &std::fs::read(&note).unwrap());
    std::fs::write(&note, &announced).unwrap();
    let o = vlt(&dir, &["list"], &[PASSWORD]);
    assert!(!o.status.success());
    says(&o, "もう一方を試してください");
    std::fs::create_dir(dir.join("checkpoint.note-kept-in-a-file")).unwrap();
    let o = vlt(&dir, &["list"], &["another dummy"]);
    assert!(!o.status.success(), "still unconfirmed, so not a success");
    says(&o, "まだ終わっていません");
    std::fs::remove_dir(dir.join("checkpoint.note-kept-in-a-file")).unwrap();
    let o = vlt(&dir, &["list"], &["another dummy"]);
    assert!(o.status.success());
    says(&o, "鍵の入れ替えが完了しました");
    assert!(vlt(&dir, &["list"], &["another dummy"]).stderr.is_empty(), "said once");

    // The old vault put back before confirmation.
    std::fs::write(&db, &old_db).unwrap();
    std::fs::write(&note, &announced).unwrap();
    says(&vlt(&dir, &["list"], &[PASSWORD]), "鍵の入れ替えが終わっていません");
    let o = vlt(&dir, &["add", "more"], &[PASSWORD, "x"]);
    assert!(!o.status.success());
    says(&o, "保存していません");
    says(&vlt(&dir, &["rotate-cancel"], &[PASSWORD]), "取りやめました");
    assert!(vlt(&dir, &["add", "more"], &[PASSWORD, "x"]).status.success());
}

/// The checkpoint as it stands between the swap and the confirmation. Both end in "no successor".
fn announce(old: &[u8], new: &[u8]) -> Vec<u8> {
    let (owner, vault, head) = (&new[3..21], &new[21..39], &new[39..75]);
    assert!(old.ends_with(&[4, 1, 5, 0x80]) && new.len() == old.len());
    // Fields 1, 2 and 3 of a checkpoint become fields 0, 1 and 2 of the successor.
    let renumber = |field: &[u8]| [&[field[0] - 1], &field[1..]].concat();
    let (owner, vault, head) = (renumber(owner), renumber(vault), renumber(&head[..35]));
    [&old[..old.len() - 1], &[0x81, 0xA3], &owner, &vault, &head].concat()
}

#[test]
fn a_secret_can_be_changed_and_removed() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("v");
    assert!(vlt(&dir, &["init"], &[PASSWORD]).status.success());
    assert!(vlt(&dir, &["add", TITLE, USER], &[PASSWORD, "first"]).status.success());
    assert!(vlt(&dir, &["edit", TITLE], &[PASSWORD, SECRET]).status.success());
    assert_eq!(vlt(&dir, &["show", TITLE], &[PASSWORD]).stdout, format!("{SECRET}\n").as_bytes());
    assert!(vlt(&dir, &["remove", TITLE], &[PASSWORD]).status.success());
    assert!(vlt(&dir, &["list"], &[PASSWORD]).stdout.is_empty());
    for command in ["show", "edit", "remove"] {
        assert!(!vlt(&dir, &[command, TITLE], &[PASSWORD, "x"]).status.success());
    }
}

#[test]
fn a_1password_export_is_brought_in() {
    let tmp = tempfile::tempdir().unwrap();
    let (dir, file) = (tmp.path().join("v"), tmp.path().join("export.1pux"));
    let mut z = zip::ZipWriter::new(std::fs::File::create(&file).unwrap());
    z.start_file("export.data", zip::write::SimpleFileOptions::default()).unwrap();
    // One more than an item keeps, so one is left behind and said.
    let history = vec![format!(r#"{{"value":"{USER}"}}"#); vault_types::limits::EARLIER + 1].join(",");
    write!(z, r#"{{"accounts":[{{"vaults":[{{"items":[{{"categoryUuid":"001","overview":{{"title":"{TITLE}"}},
        "details":{{"loginFields":[{{"value":"{SECRET}","designation":"password"}}],"passwordHistory":[{history}]}}}}]}}]}}]}}"#).unwrap();
    z.finish().unwrap();
    assert!(vlt(&dir, &["init"], &[PASSWORD]).status.success());
    let o = vlt(&dir, &["import", file.to_str().unwrap()], &[PASSWORD]);
    assert!(o.status.success());
    let said = String::from_utf8(o.stdout).unwrap();
    assert!(said.contains("1件を取り込みました") && said.contains("古いパスワードの履歴: 1件"));
    assert_clean("import output", &[said.into_bytes(), o.stderr].concat());
    assert_eq!(vlt(&dir, &["show", TITLE], &[PASSWORD]).stdout, format!("{SECRET}\n").as_bytes());
    assert!(file.exists(), "the owner deletes it, not us");
    let rows = format!("name,url,username,password\nx,https://a.test,{USER},{SECRET}\nbroken\n");
    std::fs::write(&file, rows).unwrap();
    let o = vlt(&dir, &["import", file.to_str().unwrap()], &[PASSWORD]);
    let said = String::from_utf8(o.stdout).unwrap();
    assert!(said.contains("1件を取り込みました") && said.contains("取り込めなかった行: 3"));
    assert_clean("import output", &[said.into_bytes(), o.stderr].concat());
    std::fs::write(&file, "broken").unwrap();
    assert!(!vlt(&dir, &["import", file.to_str().unwrap()], &[PASSWORD]).status.success());
}
