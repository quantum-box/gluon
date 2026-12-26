//! What a power cut can leave on disk.
//!
//! 1. A helper process uses the vault while `power/record.c` records every change it asks for.
//! 2. For every moment in that recording, the disk is rebuilt as a power cut could have left it:
//!    whatever was not yet forced to disk may be missing, torn, or have overtaken something else.
//! 3. Each of those disks is opened with the real vault. Whatever was confirmed must be there,
//!    nothing broken may be accepted, and the vault must be usable again.
//!
//! The model is harsher than the documentation of any one file system: `fsync` alone only hands
//! data to the drive, which may still lose or reorder it; only `F_FULLFSYNC` makes it permanent;
//! and a file's name is permanent only once its directory was synced.
#![cfg(target_os = "macos")]

use std::collections::{BTreeMap, HashSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use vault_crypto::{Key, OsEntropy, random};
use vault_format::{ItemKind, ItemPayload};
use vault_platform::{CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, Session, Status, Vault, create, restore, verify_backup};
use vault_store::Store;
use vault_types::*;

type Files = Vault<Store, FileCheckpoint>;
type Contents = BTreeMap<u8, String>;

// ------------------------------------------------------------------ the recorded story

const PASSWORDS: [&[u8]; 3] = [b"dummy 0", b"dummy 1", b"dummy 2"];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Step {
    Create,
    Put(u8, &'static str),
    /// Closes the vault and opens it again.
    Reopen,
    Code,
    Backup,
    Rotate,
    Restore,
}

const STORY: [Step; 14] = [
    Step::Create,
    // Early, because checking with the code is far quicker than with a password.
    Step::Code,
    Step::Put(1, "a"),
    Step::Put(2, "big"),
    Step::Put(1, "b"),
    Step::Reopen,
    Step::Put(3, "c"),
    Step::Put(1, "d"),
    Step::Backup,
    Step::Rotate,
    Step::Put(1, "e"),
    Step::Reopen,
    Step::Put(4, "f"),
    Step::Restore,
];

fn secret(s: &str) -> String {
    if s == "big" { "big".repeat(20_000) } else { s.into() }
}

fn load(dir: &Path, db: &str, note: &str) -> Result<Files> {
    Vault::load(&dir.join(db), FileCheckpoint::new(dir.join(note)), Box::new(OsEntropy))
}

fn put(v: &mut Files, s: &Session, item: u8, value: &str) -> Result<()> {
    let id = ItemId([item; 16]);
    let base = v.items(s)?.contains(&id).then(|| v.read(s, id).map(|r| r.0)).transpose()?;
    let mut p = ItemPayload::new(ItemKind::Note, "dummy");
    p.secret = secret(value);
    if v.put(s, RequestId(random(&OsEntropy)?), id, base, &p)?.anchored { Ok(()) } else { Err(VaultError::AnchorPending) }
}

fn contents(v: &Files, s: &Session) -> Result<Contents> {
    v.items(s)?.into_iter().map(|i| Ok((i.0[0], v.read(s, i)?.1.secret.clone()))).collect()
}

fn mark(text: &str) {
    std::io::stderr().write_all(format!("@@{text}\n").as_bytes()).unwrap();
}

/// Not a test by itself: the process whose disk operations are recorded.
#[test]
#[ignore = "helper process"]
fn actor() {
    let Some(dir) = std::env::var_os("POWER_DIR").map(PathBuf::from) else { return };
    let main = || load(&dir, "vault.db", "checkpoint").unwrap();
    let mut open: Option<(Files, Session)> = None;
    let mut password = PASSWORDS[0];
    let unlock = |password: &[u8]| {
        let mut v = main();
        let s = v.unlock(Credential::Password(password)).unwrap();
        (v, s)
    };
    for step in STORY {
        mark("try");
        match (step, open.as_mut()) {
            (Step::Create, _) => {
                create(&dir.join("vault.db"), &mut FileCheckpoint::new(dir.join("checkpoint")), password, &OsEntropy).unwrap();
            }
            (Step::Put(item, value), Some((v, s))) => put(v, s, item, value).unwrap(),
            (Step::Code, Some((v, s))) => {
                let (new, code) = v.prepare_recovery(s, Credential::Password(password)).unwrap();
                mark(&code);
                assert!(v.confirm_recovery(s, &new, &Key::from_code(&code).unwrap()).unwrap());
            }
            (Step::Backup, Some((v, s))) => {
                v.backup(s, &dir.join("backup"), Credential::Password(password)).unwrap();
            }
            (Step::Rotate, Some((v, s))) => {
                let (new, code) = v.prepare_rotation(s, Credential::Password(password)).unwrap();
                mark(&code);
                password = PASSWORDS[1];
                assert!(v.rotate(s, new, &Key::from_code(&code).unwrap(), password).unwrap());
            }
            (Step::Restore, _) => {
                let note = &mut FileCheckpoint::new(dir.join("note2"));
                let old = Credential::Password(PASSWORDS[0]);
                restore(&dir.join("backup"), old, None, &dir.join("second.db"), note, PASSWORDS[2], &OsEntropy).unwrap();
            }
            (Step::Reopen, _) => {}
            (step, None) => panic!("{step:?} needs an open vault"),
        }
        mark("ok");
        if matches!(step, Step::Create | Step::Rotate | Step::Reopen) {
            drop(open.take());
            open = Some(unlock(password));
        }
    }
}

/// Not a test by itself: opens what a power cut left and uses it, so that a second one can hit.
#[test]
#[ignore = "helper process"]
fn repairer() {
    let Some(dir) = std::env::var_os("POWER_DIR").map(PathBuf::from) else { return };
    let codes = std::env::var("POWER_CODES").unwrap();
    let keys: Vec<_> = codes.lines().map(|c| Key::from_code(c).unwrap()).collect();
    // The first code may not have been registered yet; the password then still works.
    let credential = |n: usize| keys.get(n).map_or(Credential::Password(PASSWORDS[0]), Credential::Recovery);
    let mut v = load(&dir, "vault.db", "checkpoint").unwrap();
    let (n, mut s) = (0..=keys.len()).find_map(|n| Some((n, v.unlock(credential(n)).ok()?))).unwrap();
    if v.status(&s).unwrap() == Status::Interrupted {
        v.cancel_rotation(&s).unwrap();
        s = v.unlock(credential(n)).unwrap();
    }
    mark("repair");
    put(&mut v, &s, 8, "repair").unwrap();
    mark("repaired");
}

// ------------------------------------------------------------------ the disk

#[derive(Clone, Debug)]
enum Op {
    Create { file: u64, name: String },
    Write { file: u64, at: usize, data: Vec<u8> },
    Truncate { file: u64, len: usize },
    Rename { from: String, to: String },
    Link { from: String, to: String },
    Unlink { name: String },
    Sync { file: u64, name: String, full: bool },
    Mark(String),
}

fn parse(log: &[u8]) -> Vec<Op> {
    let mut rest = log;
    let mut take = |n: usize| {
        let (a, b) = rest.split_at(n);
        rest = b;
        a.to_vec()
    };
    let mut ops = Vec::new();
    let mut left = log.len();
    while left > 0 {
        let op = take(1)[0];
        let file = u64::from_le_bytes(take(8).try_into().unwrap());
        let n = u64::from_le_bytes(take(8).try_into().unwrap()) as usize;
        let len = u32::from_le_bytes(take(4).try_into().unwrap()) as usize;
        let name = String::from_utf8(take(len)).unwrap();
        let size = u32::from_le_bytes(take(4).try_into().unwrap()) as usize;
        let data = take(size);
        left -= 25 + len + size;
        let text = || String::from_utf8(data.clone()).unwrap();
        ops.push(match op {
            b'C' => Op::Create { file, name },
            b'W' => Op::Write { file, at: n, data },
            b'T' => Op::Truncate { file, len: n },
            b'R' => Op::Rename { from: name, to: text() },
            b'L' => Op::Link { from: name, to: text() },
            b'U' => Op::Unlink { name },
            b'S' | b'F' => Op::Sync { file, name, full: op == b'F' },
            b'M' => Op::Mark(text().trim_start_matches("@@").trim_end().into()),
            _ => panic!("the recorder cannot follow this: {name}"),
        });
    }
    ops
}

const SECTOR: usize = 512;

/// How much of an operation reached the disk.
#[derive(Clone, Copy, PartialEq)]
enum Kept {
    No,
    Yes,
    /// Only some 512-byte sectors of a write, chosen by this seed.
    Torn(u64),
}

#[derive(Clone, Default)]
struct Disk {
    names: BTreeMap<String, u64>,
    data: BTreeMap<u64, Vec<u8>>,
}

fn mix(mut x: u64) -> u64 {
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

impl Disk {
    /// `inode` is what a name meant when the operation was issued, whatever survives of it.
    fn apply(&mut self, op: &Op, kept: Kept, inode: Option<u64>) {
        if kept == Kept::No {
            return;
        }
        match op {
            Op::Create { file, name } => {
                self.names.insert(name.clone(), *file);
            }
            Op::Write { file, at, data } => {
                let f = self.data.entry(*file).or_default();
                for (i, part) in data.chunks(SECTOR).enumerate() {
                    if matches!(kept, Kept::Torn(seed) if mix(seed ^ mix(i as u64 + 1)) & 1 == 0) {
                        continue;
                    }
                    let start = at + i * SECTOR;
                    f.resize(f.len().max(start + part.len()), 0);
                    f[start..start + part.len()].copy_from_slice(part);
                }
            }
            Op::Truncate { file, len } => self.data.entry(*file).or_default().resize(*len, 0),
            Op::Rename { from, to } => {
                self.names.remove(from);
                self.names.insert(to.clone(), inode.unwrap());
            }
            Op::Link { to, .. } => {
                self.names.insert(to.clone(), inode.unwrap());
            }
            Op::Unlink { name } => {
                self.names.remove(name);
            }
            Op::Sync { .. } | Op::Mark(_) => {}
        }
    }

    fn files(&self) -> impl Iterator<Item = (&String, &[u8])> {
        self.names.iter().map(|(n, i)| (n, self.data.get(i).map_or(&[][..], Vec::as_slice)))
    }

    fn fingerprint(&self) -> u64 {
        let mut h = DefaultHasher::new();
        self.files().for_each(|f| f.hash(&mut h));
        h.finish()
    }

    fn read(dir: &Path) -> Self {
        let mut d = Self::default();
        for e in std::fs::read_dir(dir).unwrap().map(|e| e.unwrap()) {
            let file = e.metadata().unwrap().ino();
            d.names.insert(e.file_name().into_string().unwrap(), file);
            d.data.insert(file, std::fs::read(e.path()).unwrap());
        }
        d
    }

    fn write_to(&self, dir: &Path) {
        std::fs::create_dir_all(dir).unwrap();
        self.files().for_each(|(n, d)| std::fs::write(dir.join(n), d).unwrap());
    }
}

/// The recording, with what each name meant at the time.
struct Tape {
    before: Disk,
    ops: Vec<Op>,
    inodes: Vec<Option<u64>>,
}

impl Tape {
    fn new(before: Disk, ops: Vec<Op>) -> Self {
        let mut live = before.clone();
        let inodes = ops
            .iter()
            .map(|op| {
                let inode = match op {
                    Op::Rename { from, .. } | Op::Link { from, .. } => Some(live.names[from]),
                    _ => None,
                };
                live.apply(op, Kept::Yes, inode);
                inode
            })
            .collect();
        Self { before, ops, inodes }
    }

    fn build(&self, end: usize, kept: impl Fn(usize) -> Kept) -> Disk {
        let mut d = self.before.clone();
        (0..end).for_each(|i| d.apply(&self.ops[i], kept(i), self.inodes[i]));
        d
    }

    /// Changes before `end` that a power cut may still undo. `ignored` syncs are treated as missing.
    fn pending(&self, end: usize, ignored: &dyn Fn(&Op) -> bool) -> Vec<usize> {
        let mut waiting: Vec<(usize, bool)> = Vec::new(); // (operation, handed to the drive)
        for (i, op) in self.ops[..end].iter().enumerate() {
            match op {
                Op::Mark(_) => {}
                Op::Sync { .. } if ignored(op) => {}
                Op::Sync { file, name, full } => {
                    for (j, sent) in &mut waiting {
                        *sent |= match &self.ops[*j] {
                            Op::Write { file: f, .. } | Op::Truncate { file: f, .. } => f == file,
                            _ => name.is_empty(),
                        };
                    }
                    if *full {
                        waiting.retain(|(_, sent)| !sent);
                    }
                }
                _ => waiting.push((i, false)),
            }
        }
        waiting.into_iter().map(|(i, _)| i).collect()
    }
}

// ------------------------------------------------------------------ what must hold

/// What the owner was told by the time of the power cut.
#[derive(Clone, Default)]
struct Told {
    /// Steps confirmed, and whether another one had begun.
    done: usize,
    trying: bool,
    codes: Vec<String>,
    /// One more item, saved after an earlier power cut: attempted, confirmed.
    repair: (bool, bool),
}

fn told(ops: &[Op], mut t: Told) -> Told {
    for op in ops {
        match op {
            Op::Mark(m) if m == "try" => t.trying = true,
            Op::Mark(m) if m == "ok" => (t.done, t.trying) = (t.done + 1, false),
            Op::Mark(m) if m == "repair" => t.repair.0 = true,
            Op::Mark(m) if m == "repaired" => t.repair.1 = true,
            Op::Mark(code) => t.codes.push(code.clone()),
            _ => {}
        }
    }
    t
}

fn after(steps: usize) -> Contents {
    let mut c = Contents::new();
    for s in &STORY[..steps] {
        if let Step::Put(item, value) = s {
            c.insert(*item, secret(value));
        }
    }
    c
}

fn position(step: Step) -> usize {
    STORY.iter().position(|s| *s == step).unwrap() + 1
}

/// What unlocking had to put right.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Repair {
    Nothing,
    /// The checkpoint was behind the database.
    Behind,
    /// SQLite had a write to undo.
    Journal,
    /// The keys were being replaced: still the old vault, or already the new one.
    Interrupted,
    Replaced,
}

fn check(dir: &Path, t: &Told) -> std::result::Result<Repair, String> {
    let mut repair = Repair::Nothing;
    let note = |name: &str| FileCheckpoint::new(dir.join(name)).load().map_err(|e| format!("checkpoint: {e:?}"));
    let could_be = [Some(t.done), t.trying.then_some(t.done + 1)];
    let could_be: Vec<usize> = could_be.into_iter().flatten().collect();
    let code = |steps: usize| {
        let n = usize::from(steps >= position(Step::Code)) + usize::from(steps >= position(Step::Rotate));
        n.checked_sub(1).and_then(|n| t.codes.get(n)).map(|c| Key::from_code(c).unwrap())
    };

    // The vault itself.
    let before = note("checkpoint")?;
    if could_be.iter().all(|n| *n > 0) || load(dir, "vault.db", "checkpoint").is_ok() {
        let mut seen = Vec::new();
        let journal = std::fs::read(dir.join("vault.db-journal")).is_ok_and(|j| j.first().is_some_and(|b| *b != 0));
        let opened = could_be.iter().filter(|n| **n > 0).find_map(|n| {
            let key = code(*n);
            let credential = key.as_ref().map_or(Credential::Password(PASSWORDS[0]), Credential::Recovery);
            let r = load(dir, "vault.db", "checkpoint").and_then(|mut v| v.unlock(credential).map(|s| (*n, v, s)));
            r.map_err(|e| seen.push(e)).ok()
        });
        let (steps, mut v, s) = opened.ok_or_else(|| format!("locked out: {seen:?}"))?;
        let found = contents(&v, &s).map_err(|e| format!("unreadable: {e:?}"))?;
        let mut known = found.clone();
        let repaired = known.remove(&8);
        if t.repair.1 && repaired.is_none() || !t.repair.0 && repaired.is_some() || !could_be.iter().any(|n| after(*n) == known) {
            return Err(format!("a confirmed save is missing: {:?}", found.iter().map(|(k, v)| (k, &v[..1])).collect::<Vec<_>>()));
        }
        // "Done" is said only once the checkpoint says so too: until then, an older vault could be put back.
        let status = v.status(&s).unwrap();
        let caught_up = before != note("checkpoint")?;
        let settled = t.done > 0 && if t.repair.0 { t.repair.1 } else { !t.trying };
        if settled && (caught_up || status != Status::Normal) {
            return Err(format!("confirmed before the checkpoint was saved ({status:?})"));
        }
        repair = match status {
            Status::Unconfirmed => return Err("still unconfirmed on a healthy disk".into()),
            Status::Interrupted => Repair::Interrupted,
            Status::Replaced => Repair::Replaced,
            Status::Normal if journal => Repair::Journal,
            Status::Normal if caught_up => Repair::Behind,
            Status::Normal => Repair::Nothing,
        };
        // And it is a working vault again, also after the next restart.
        let again = || -> Result<Contents> {
            let key = code(steps);
            let credential = key.as_ref().map_or(Credential::Password(PASSWORDS[0]), Credential::Recovery);
            let s = if status == Status::Interrupted {
                v.cancel_rotation(&s)?;
                v.unlock(credential)?
            } else {
                s
            };
            put(&mut v, &s, 9, "later")?;
            drop(v);
            let mut v = load(dir, "vault.db", "checkpoint")?;
            let s = v.unlock(credential)?;
            contents(&v, &s)
        };
        let mut want = found;
        want.insert(9, "later".into());
        match again() {
            Ok(c) if c == want => {}
            other => return Err(format!("cannot be used afterwards ({status:?}): {:?}", other.map(|c| c.len()))),
        }
    } else {
        // Never confirmed and not there: creating it again must work.
        let r = create(&dir.join("vault.db"), &mut FileCheckpoint::new(dir.join("checkpoint")), PASSWORDS[0], &OsEntropy);
        r.map_err(|e| format!("creating it again fails: {e:?}"))?;
    }

    // A backup under its final name is complete, confirmed or not.
    let backup = dir.join("backup");
    let made = position(Step::Backup);
    if backup.exists() || t.done >= made {
        let key = Key::from_code(&t.codes[0]).unwrap();
        let r = verify_backup(&backup, Credential::Recovery(&key), None).map_err(|e| format!("broken backup: {e:?}"))?;
        if r.items != after(made).len() {
            return Err("incomplete backup".into());
        }
    }

    // The restored vault.
    let restored = position(Step::Restore);
    if t.done >= restored || (t.done + 1 == restored && t.trying) {
        let saved = || FileCheckpoint::new(dir.join("note2"));
        let before = note("note2")?;
        if t.done < restored && !dir.join("second.db").exists() {
            let key = Key::from_code(&t.codes[0]).unwrap();
            restore(&backup, Credential::Recovery(&key), None, &dir.join("second.db"), &mut saved(), PASSWORDS[2], &OsEntropy)
                .map_err(|e| format!("restoring again fails: {e:?}"))?;
        }
        let r = load(dir, "second.db", "note2").and_then(|mut v| {
            let s = v.unlock(Credential::Password(PASSWORDS[2]))?;
            // Restoring gives items new numbers, so compare only the secrets.
            v.items(&s)?.into_iter().map(|i| Ok(v.read(&s, i)?.1.secret.clone())).collect::<Result<Vec<_>>>()
        });
        if t.done >= restored && before != note("note2")? {
            return Err("restoring was confirmed before the checkpoint was saved".into());
        }
        let mut want: Vec<_> = after(made).into_values().collect();
        want.sort();
        match r.map(|mut c| { c.sort(); c }) {
            Ok(c) if c == want => {}
            other => return Err(format!("restored vault: {:?}", other.map(|c| c.len()))),
        }
    }
    Ok(repair)
}

// ------------------------------------------------------------------ every power cut

/// Faults put in on purpose. Mostly a disk that lies: these syncs are treated as if they had never happened.
/// If no power cut can then do harm, the check could not have noticed a missing sync either.
type Lie = (&'static str, fn(&Op) -> bool);
const EARLY: &str = "confirmed too early";
const LIES: [Lie; 11] = [
    ("none", |_| false),
    (EARLY, |_| false),
    ("every sync", |_| true),
    ("database", |o| synced(o, &["vault.db"])),
    ("journal", |o| synced(o, &["vault.db-journal"])),
    ("directory", |o| synced(o, &[""])),
    ("directory, by SQLite", |o| synced(o, &[""]) && matches!(o, Op::Sync { full: false, .. })),
    ("checkpoint", |o| synced(o, &["checkpoint.note-kept-in-a-file"])),
    ("new vault", |o| matches!(o, Op::Sync { name, .. } if name.ends_with("-staging"))),
    ("backup", |o| matches!(o, Op::Sync { name, .. } if name.ends_with(".vlt-partial"))),
    ("second checkpoint", |o| synced(o, &["note2.note-kept-in-a-file"])),
];

fn synced(op: &Op, names: &[&str]) -> bool {
    matches!(op, Op::Sync { name, .. } if names.contains(&name.as_str()))
}

const RANDOM: u64 = 6;

/// Which of the pending changes made it, for one power cut.
fn outcomes(pending: &[usize], end: usize) -> Vec<BTreeMap<usize, Kept>> {
    let all: BTreeMap<_, _> = pending.iter().map(|i| (*i, Kept::Yes)).collect();
    let none: BTreeMap<_, _> = pending.iter().map(|i| (*i, Kept::No)).collect();
    let mut out = vec![all.clone(), none.clone()];
    for i in pending {
        for (base, kept) in [(&all, Kept::No), (&all, Kept::Torn(1)), (&none, Kept::Yes), (&none, Kept::Torn(2))] {
            let mut o = base.clone();
            o.insert(*i, kept);
            out.push(o);
        }
    }
    for round in 0..RANDOM {
        let pick = |i: &usize| {
            let r = mix(mix(end as u64) ^ (round << 32) ^ *i as u64);
            (*i, [Kept::No, Kept::Yes, Kept::Torn(r)][(r % 3) as usize])
        };
        out.push(pending.iter().map(pick).collect());
    }
    out
}

type Failures = BTreeMap<String, (usize, usize)>;
type Unfinished = BTreeMap<Repair, Vec<(u64, Disk, Told)>>;

/// Opens every disk a power cut could leave during `tape`, from operation `from` on. Returns how
/// many there were, what went wrong, and the disks that needed repair.
fn cut_everywhere(tape: &Tape, from: usize, start: &Told, ignored: fn(&Op) -> bool, root: &Path, first_only: bool, workers: usize) -> (usize, Failures, Unfinished) {
    let (seen, bad) = (Mutex::new(HashSet::new()), Mutex::new(Failures::new()));
    let (cut, stop, unfinished) = (AtomicUsize::new(from), AtomicBool::new(false), Mutex::new(Unfinished::new()));
    std::thread::scope(|scope| {
        for worker in 0..workers {
            let (seen, bad, cut, stop, unfinished) = (&seen, &bad, &cut, &stop, &unfinished);
            scope.spawn(move || {
                loop {
                    let n = cut.fetch_add(1, Ordering::Relaxed);
                    if n > tape.ops.len() || stop.load(Ordering::Relaxed) {
                        return;
                    }
                    // Backwards when one failure is enough: what is written last is otherwise found last.
                    let end = if first_only { tape.ops.len() + from - n } else { n };
                    let t = told(&tape.ops[..end], start.clone());
                    let pending = tape.pending(end, &ignored);
                    for (n, o) in outcomes(&pending, end).into_iter().enumerate() {
                        let disk = tape.build(end, |i| o.get(&i).copied().unwrap_or(Kept::Yes));
                        let print = disk.fingerprint();
                        if !seen.lock().unwrap().insert((print, t.done, t.trying, t.repair)) {
                            continue;
                        }
                        let dir = root.join(format!("{worker}-{end}-{n}"));
                        disk.write_to(&dir);
                        match check(&dir, &t) {
                            Err(e) => {
                                bad.lock().unwrap().entry(e).or_insert((0, end)).0 += 1;
                                stop.store(first_only, Ordering::Relaxed);
                            }
                            Ok(Repair::Nothing) => {}
                            Ok(repair) => unfinished.lock().unwrap().entry(repair).or_default().push((print, disk, t.clone())),
                        }
                        std::fs::remove_dir_all(&dir).unwrap();
                    }
                }
            });
        }
    });
    let mut unfinished = unfinished.into_inner().unwrap();
    unfinished.values_mut().for_each(|u| u.sort_by_key(|u| u.0)); // arbitrary, so the first few are a fair sample
    let disks = seen.into_inner().unwrap().len();
    (disks, bad.into_inner().unwrap(), unfinished)
}

fn describe(tape: &Tape, bad: &Failures) {
    for (e, (n, end)) in bad {
        let last = tape.ops[..*end].iter().rev().find(|o| !matches!(o, Op::Mark(_)));
        let last = last.map(|o| format!("{o:?}").chars().take(90).collect::<String>());
        mark(&format!("BAD {n}x {e} | first at {end}, after {last:?}"));
    }
}

/// Says "ok" just before the last checkpoint of each step is written instead of after it.
fn hurry(ops: &mut Vec<Op>) {
    for i in 0..ops.len() {
        if matches!(&ops[i], Op::Mark(m) if m == "ok") {
            let last = ops[..i].iter().rposition(|o| matches!(o, Op::Create { name, .. } if name == "checkpoint.note-kept-in-a-file"));
            let begun = ops[..i].iter().rposition(|o| matches!(o, Op::Mark(m) if m == "try"));
            if let Some(at) = last.filter(|at| Some(*at) > begun) {
                let ok = ops.remove(i);
                ops.insert(at, ok);
            }
        }
    }
}

/// How many disks of each kind of repair are cut again.
const EACH: usize = 8;
const KILLS: usize = 24;

/// Lets a new process use `disk` and records that. With `kept`, the first process was only killed:
/// what it had not yet forced to disk can still be lost by a cut that comes later.
fn use_again(shim: &Path, root: &Path, disk: &Disk, t: &Told, kept: Option<&[Op]>) -> (Tape, usize) {
    let (dir, log) = (root.join("vault"), root.join("tape"));
    disk.write_to(&dir);
    let before = Disk::read(&dir);
    let r = helper(shim, "repairer").env("POWER_DIR", &dir).env("POWER_LOG", &log).env("POWER_CODES", t.codes.join("\n")).output().unwrap();
    assert!(r.status.success(), "{}", String::from_utf8_lossy(&r.stderr));
    let mut ops = parse(&std::fs::read(&log).unwrap());
    let (tape, from) = match kept {
        None => (Tape::new(before, ops), 0),
        Some(first) => {
            // The copy has new inode numbers; give the files their old ones back.
            let old: BTreeMap<u64, u64> = before.names.iter().map(|(n, i)| (*i, disk.names[n])).collect();
            for op in &mut ops {
                if let Op::Write { file, .. } | Op::Truncate { file, .. } | Op::Sync { file, .. } = op {
                    *file = *old.get(file).unwrap_or(file);
                }
            }
            (Tape::new(Disk::default(), [first, &ops].concat()), first.len())
        }
    };
    let real = Disk::read(&dir).fingerprint();
    assert!(tape.build(tape.ops.len(), |_| Kept::Yes).fingerprint() == real, "the second recording is incomplete");
    (tape, from)
}

/// Not a test by itself: opens the rebuilt disks, with real syncing switched off to be quick.
#[test]
#[ignore = "helper process"]
fn examiner() {
    let Some(log) = std::env::var_os("POWER_TAPE") else { return };
    let lie = std::env::var("POWER_LIE").unwrap();
    let ignored = LIES.iter().find(|l| l.0 == lie).unwrap().1;
    let honest = lie == "none";
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let mut ops = parse(&std::fs::read(log).unwrap());
    if lie == EARLY {
        hurry(&mut ops);
    }
    let tape = Tape::new(Disk::default(), ops);
    let (disks, bad, unfinished) = cut_everywhere(&tape, 0, &Told::default(), ignored, &root, !honest, 10);
    mark(&format!("{} moments, {disks} different disks", tape.ops.len() + 1));
    describe(&tape, &bad);
    if !honest || !bad.is_empty() {
        return;
    }

    // And again while recovering from the first one.
    let shim = PathBuf::from(std::env::var_os("DYLD_INSERT_LIBRARIES").unwrap());
    let kinds: Vec<_> = unfinished.iter().map(|(k, v)| (*k, v.len().min(EACH))).collect();
    assert_eq!(kinds.len(), 4, "every kind of repair must occur: {kinds:?}");
    let usable = |t: &Told| t.done > 0 && t.done + 1 < position(Step::Restore);
    let mut jobs: Vec<(Disk, Told, Option<usize>)> =
        unfinished.into_values().flat_map(|v| v.into_iter().filter(|u| usable(&u.2)).take(EACH)).map(|(_, d, t)| (d, t, None)).collect();
    let again = jobs.len();

    // Or the process was killed first, and the power went only while the next one was at work.
    let mut kills: Vec<usize> =
        (1..tape.ops.len()).filter(|k| usable(&told(&tape.ops[..*k], Told::default())) && !tape.pending(*k, &ignored).is_empty()).collect();
    let renamed = |k: usize| matches!(&tape.ops[k - 1], Op::Rename { to, .. } if to == "checkpoint");
    kills.sort_by_key(|k| (!renamed(*k), mix(*k as u64)));
    for k in kills.into_iter().take(KILLS) {
        jobs.push((tape.build(k, |_| Kept::Yes), told(&tape.ops[..k], Told::default()), Some(k)));
    }

    let next = AtomicUsize::new(0);
    let totals = Mutex::new([(0, 0), (0, 0)]);
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| {
                loop {
                    let n = next.fetch_add(1, Ordering::Relaxed);
                    let Some((disk, t, kill)) = jobs.get(n) else { return };
                    let root = root.join(format!("again-{n}"));
                    let (tape, from) = use_again(&shim, &root, disk, t, kill.map(|k| &tape.ops[..k]));
                    let start = if kill.is_some() { Told::default() } else { t.clone() };
                    let (d, bad, _) = cut_everywhere(&tape, from, &start, ignored, &root, false, 2);
                    describe(&tape, &bad);
                    let total = &mut totals.lock().unwrap()[usize::from(kill.is_some())];
                    *total = (total.0 + tape.ops.len() + 1 - from, total.1 + d);
                }
            });
        }
    });
    let [second, killed] = totals.into_inner().unwrap();
    mark(&format!("again during {again} recoveries {kinds:?}: {} moments, {} different disks", second.0, second.1));
    mark(&format!("after {KILLS} kills: {} moments, {} different disks", killed.0, killed.1));
}

fn helper(shim: &Path, name: &str) -> Command {
    let mut c = Command::new(std::env::current_exe().unwrap());
    c.args(["--exact", name, "--ignored", "--nocapture"]);
    c.env("DYLD_INSERT_LIBRARIES", shim).stdout(Stdio::null()).stderr(Stdio::piped());
    c
}

struct Recording {
    tmp: tempfile::TempDir,
    shim: PathBuf,
}

fn record() -> Recording {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let shim = root.join("record.dylib");
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/power/record.c");
    assert!(Command::new("cc").args(["-O1", "-Wall", "-Werror", "-dynamiclib", "-o"]).arg(&shim).arg(source).status().unwrap().success());
    let dir = root.join("vault");
    std::fs::create_dir(&dir).unwrap();
    let r = helper(&shim, "actor").env("POWER_DIR", &dir).env("POWER_LOG", root.join("tape")).output().unwrap();
    assert!(r.status.success(), "{}", String::from_utf8_lossy(&r.stderr));

    // The recording is only worth something if it is complete: replayed in full,
    // it must give exactly the files that are really there.
    let tape = Tape::new(Disk::default(), parse(&std::fs::read(root.join("tape")).unwrap()));
    let replayed = tape.build(tape.ops.len(), |_| Kept::Yes);
    let real = Disk::read(&dir);
    assert!(replayed.fingerprint() == real.fingerprint(), "the recording missed something: {:?} {:?}", replayed.names, real.names);
    assert_eq!(told(&tape.ops, Told::default()).done, STORY.len());
    Recording { tmp, shim }
}

fn examine(r: &Recording, lie: &str) -> Vec<String> {
    let mut c = helper(&r.shim, "examiner");
    c.env("POWER_FAST", "1").env("POWER_TAPE", r.tmp.path().join("tape")).env("POWER_LIE", lie);
    let out = c.output().unwrap();
    let text = String::from_utf8_lossy(&out.stderr).into_owned();
    assert!(out.status.success(), "{text}");
    text.lines().filter_map(|l| l.strip_prefix("@@")).map(Into::into).collect()
}

#[test]
fn a_power_cut_at_any_moment_loses_nothing_confirmed() {
    let report = examine(&record(), "none");
    println!("{}", report.join("\n"));
    assert!(!report.iter().any(|l| l.starts_with("BAD")) && report.len() == 3, "{}", report.join("\n"));
}

#[test]
fn a_missing_sync_would_be_noticed() {
    let r = record();
    // A fault that names no real file would test nothing, for instance after a file was renamed.
    let ops = parse(&std::fs::read(r.tmp.path().join("tape")).unwrap());
    for (lie, hits) in &LIES[2..] {
        assert!(ops.iter().any(|o| matches!(o, Op::Sync { .. }) && hits(o)), "this fault matches nothing that was recorded: {lie}");
    }
    // Three at a time: each one uses many threads itself.
    for lies in LIES[1..].chunks(3) {
        std::thread::scope(|scope| {
            for (lie, _) in lies {
                let r = &r;
                scope.spawn(move || {
                    let report = examine(r, lie);
                    println!("fault: {lie}: {}", report.join(" / "));
                    assert!(report.iter().any(|l| l.starts_with("BAD")), "nobody would notice a missing sync: {lie}");
                });
            }
        });
    }
}
