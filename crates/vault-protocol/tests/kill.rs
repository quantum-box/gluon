//! Kills a process that is busy writing and checks that everything it confirmed is still there.

use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use vault_crypto::{OsEntropy, random};
use vault_format::{ItemKind, ItemPayload};
use vault_platform::{Checkpoint, CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, Status, Vault, create};
use vault_types::*;

const PASSWORD: Credential<'static> = Credential::Password(b"dummy");
const ITEM: ItemId = ItemId([9; 16]);
const KILLS: u64 = 40;

fn note(p: u32) -> ItemPayload {
    let mut x = ItemPayload::new(ItemKind::Note, "dummy");
    x.secret = p.to_string();
    x
}

fn load(dir: &std::path::Path) -> Vault<vault_store::Store, FileCheckpoint> {
    Vault::load(&dir.join("vault.db"), FileCheckpoint::new(dir.join("checkpoint")), Box::new(OsEntropy)).unwrap()
}

const TIMED: u32 = 8;

/// Not a test by itself: the process that gets killed.
#[test]
#[ignore = "helper process"]
fn writer() {
    let Some(dir) = std::env::var_os("VLT_KILL_DIR").map(PathBuf::from) else { return };
    let mut v = load(&dir);
    let s = v.unlock(PASSWORD).unwrap();
    let (mut base, p) = v.read(&s, ITEM).unwrap();
    let mut n: u32 = p.secret.parse().unwrap();
    let mut out = std::io::stderr();
    writeln!(out, "ack {n}").unwrap();
    loop {
        n += 1;
        base = v.put(&s, RequestId(random(&OsEntropy).unwrap()), ITEM, Some(base), &note(n)).unwrap().revision;
        writeln!(out, "ack {n}").unwrap();
    }
}

#[test]
fn killed_writers_lose_nothing_they_confirmed() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    create(&dir.join("vault.db"), &mut FileCheckpoint::new(dir.join("checkpoint")), b"dummy", &OsEntropy).unwrap();
    let mut v = load(dir);
    let s = v.unlock(PASSWORD).unwrap();
    let mut base = v.put(&s, RequestId([1; 16]), ITEM, None, &note(0)).unwrap().revision;
    // How long one write takes depends on the disk, so measure it.
    let start = Instant::now();
    for n in 1..=TIMED {
        base = v.put(&s, RequestId(random(&OsEntropy).unwrap()), ITEM, Some(base), &note(n)).unwrap().revision;
    }
    let cycle = start.elapsed() / TIMED;
    drop(v);
    let mut written = 0;
    for i in 0..KILLS {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "writer", "--ignored", "--nocapture"])
            .env("VLT_KILL_DIR", dir)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stderr.take().unwrap()).lines();
        let ack = |l: &str| l.strip_prefix("ack ")?.parse::<u32>().ok();
        // Anything else it says first is told if it never gets to work.
        let mut said = Vec::new();
        let first = lines.by_ref().map_while(|l| l.ok()).find_map(|l| ack(&l).or_else(|| { said.push(l); None }));
        let first = first.unwrap_or_else(|| panic!("writer {i} did not start: {said:?}"));
        // Spread the kill over three whole writes.
        std::thread::sleep(cycle * 3 * i as u32 / KILLS as u32);
        child.kill().unwrap();
        child.wait().unwrap();
        let acked = lines.map_while(|l| l.ok()).filter_map(|l| ack(&l)).last().unwrap_or(first);
        let mut v = load(dir);
        let s = v.unlock(PASSWORD).unwrap();
        let found: u32 = v.read(&s, ITEM).unwrap().1.secret.parse().unwrap();
        assert!(found == acked || found == acked + 1, "confirmed {acked}, found {found}");
        written = found - TIMED;
    }
    println!("{KILLS} kills, {written} writes");
    assert!(written > KILLS as u32 / 4, "the kills must land among real writes");
}

fn password(n: u32) -> Vec<u8> {
    format!("dummy {n}").into_bytes()
}

/// Large enough that SQLite writes to disk long before the new file is complete.
const BIG_ITEMS: u8 = 6;
fn big(n: u8) -> String {
    char::from(b'a' + n).to_string().repeat(600_000)
}

/// The two moments around the swap that a timer cannot be trusted to hit.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Moment {
    /// The replacement is announced, the old file is still in place.
    Announced,
    /// The new file is in place, the checkpoint still names the old one.
    Swapped,
}

/// The real checkpoint, except that it can hold the process at one moment until it is killed.
struct Holding {
    file: FileCheckpoint,
    at: Option<Moment>,
    announced: bool,
}

impl Holding {
    fn reached(&self, m: Moment) {
        if self.at == Some(m) {
            eprintln!("held");
            loop {
                std::thread::park();
            }
        }
    }
}

impl CheckpointStore for Holding {
    fn load(&self) -> Result<Option<Checkpoint>> {
        self.file.load()
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        if self.announced && c.next.is_none() {
            self.reached(Moment::Swapped);
        }
        self.file.save(c)?;
        self.announced = c.next.is_some();
        if self.announced {
            self.reached(Moment::Announced);
        }
        Ok(())
    }
}

#[test]
#[ignore = "helper process"]
fn rotator() {
    let Some(dir) = std::env::var_os("VLT_KILL_DIR").map(PathBuf::from) else { return };
    let mut n: u32 = std::env::var("VLT_KILL_FROM").unwrap().parse().unwrap();
    let at = std::env::var("VLT_KILL_AT").ok().map(|m| if m == "Announced" { Moment::Announced } else { Moment::Swapped });
    let checkpoint = Holding { file: FileCheckpoint::new(dir.join("checkpoint")), at, announced: false };
    let mut v = Vault::load(&dir.join("vault.db"), checkpoint, Box::new(OsEntropy)).unwrap();
    let mut out = std::io::stderr();
    loop {
        let old = password(n);
        let s = v.unlock(Credential::Password(&old)).unwrap();
        let (new, code) = v.prepare_rotation(&s, Credential::Password(&old)).unwrap();
        writeln!(out, "start {n}").unwrap();
        assert!(v.rotate(&s, new, &vault_crypto::Key::from_code(&code).unwrap(), &password(n + 1)).unwrap());
        n += 1;
        writeln!(out, "ack {n}").unwrap();
    }
}

#[test]
fn killing_a_key_replacement_leaves_the_old_vault_or_the_new_one() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let mut now = 0;
    create(&dir.join("vault.db"), &mut FileCheckpoint::new(dir.join("checkpoint")), &password(0), &OsEntropy).unwrap();
    let mut v = load(dir);
    let s = v.unlock(Credential::Password(&password(0))).unwrap();
    for i in 0..BIG_ITEMS {
        let mut p = ItemPayload::new(ItemKind::Note, "dummy");
        p.secret = big(i);
        v.put(&s, RequestId([i; 16]), ItemId([i; 16]), None, &p).unwrap();
    }
    drop(v);
    let mut interrupted = 0;
    for i in 0..24u64 {
        let at = match i % 8 {
            1 => Some(Moment::Announced),
            5 => Some(Moment::Swapped),
            _ => None,
        };
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "rotator", "--ignored", "--nocapture"])
            .envs(at.map(|m| ("VLT_KILL_AT", format!("{m:?}"))))
            .env("VLT_KILL_DIR", dir)
            .env("VLT_KILL_FROM", now.to_string())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut lines = BufReader::new(child.stderr.take().unwrap()).lines().map(|l| l.unwrap());
        assert!(lines.by_ref().any(|l| l.starts_with("start ")));
        if at.is_some() {
            // Finishing the replacement instead must fail here, not wait forever.
            let next = lines.by_ref().find(|l| l == "held" || l.starts_with("ack "));
            assert!(next.as_deref() == Some("held"), "the replacement never reached {at:?}");
        } else if i % 2 == 0 {
            // Anywhere in the long part: resealing, writing and rereading.
            std::thread::sleep(Duration::from_millis(i * 40));
        } else {
            // Around the swap itself, which begins when the checkpoint announces it.
            use std::os::unix::fs::MetadataExt;
            let inode = |f| std::fs::metadata(dir.join(f)).map(|m| m.ino()).ok();
            let before = inode("checkpoint");
            while inode("checkpoint") == before {
                std::thread::sleep(Duration::from_micros(50));
            }
            std::thread::sleep(Duration::from_micros(i * i * 150));
        }
        child.kill().unwrap();
        child.wait().unwrap();
        let acked = lines.filter_map(|l| l.strip_prefix("ack ")?.parse::<u32>().ok()).last().unwrap_or(now);
        let mut v = load(dir);
        let opened = [acked, acked + 1].into_iter().find_map(|n| Some((n, v.unlock(Credential::Password(&password(n))).ok()?)));
        let (n, s) = opened.expect("one of the two passwords opens it");
        let ids: Vec<_> = (0..BIG_ITEMS).map(|i| ItemId([i; 16])).collect();
        assert!(v.items(&s).unwrap() == ids);
        assert!((0..BIG_ITEMS).all(|i| v.read(&s, ItemId([i; 16])).unwrap().1.secret == big(i)));
        let status = v.status(&s).unwrap();
        match at {
            Some(Moment::Announced) => assert!(n == now && status == Status::Interrupted, "{n} {status:?}"),
            Some(Moment::Swapped) => assert!(n == now + 1 && status == Status::Replaced, "{n} {status:?}"),
            None => {}
        }
        if status == Status::Interrupted {
            interrupted += 1;
            v.cancel_rotation(&s).unwrap();
        }
        now = n;
    }
    println!("24 kills during replacement: {interrupted} reported as interrupted, reached {now}");
}
