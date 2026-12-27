//! Attempts to misuse the device secret and the rescue of a refused vault. Every secret here is a dummy.

use std::fs;
use std::path::{Path, PathBuf};
use vault_crypto::{Entropy, DeviceSecret, Key, OsEntropy, RecoverySecret, random};
use vault_format::{Freshness, ItemKind, ItemPayload};
use vault_platform::{CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, Found, Session, create, examine, rescue};
use vault_store::Store;
use vault_types::*;

type Vault = vault_protocol::Vault<Store, FileCheckpoint>;

const PASSWORD: &[u8] = b"dummy master password";
const OTHER: &[u8] = b"another dummy password";
const BY_PASSWORD: Credential<'static> = Credential::Password(PASSWORD);

struct Bed(tempfile::TempDir);

impl Bed {
    fn new() -> Self {
        let bed = Self(tempfile::tempdir().unwrap());
        create(&bed.db(), &mut bed.note(), PASSWORD, &OsEntropy).unwrap();
        bed
    }
    fn db(&self) -> PathBuf {
        self.0.path().join("vault.db")
    }
    fn note(&self) -> FileCheckpoint {
        FileCheckpoint::new(self.0.path().join("checkpoint"))
    }
    fn load(&self) -> Vault {
        Vault::load(&self.db(), self.note(), Box::new(OsEntropy)).unwrap()
    }
}

fn id() -> [u8; 16] {
    random(&OsEntropy).unwrap()
}

fn err<T>(r: Result<T>) -> VaultError {
    r.err().expect("must be refused")
}

fn add(v: &mut Vault, s: &Session, secret: &str) -> ItemId {
    let (item, mut p) = (ItemId(id()), ItemPayload::new(ItemKind::Login, "dummy title"));
    p.secret = secret.into();
    v.put(s, RequestId(id()), item, None, &p).unwrap();
    item
}

fn secrets(v: &Vault, s: &Session) -> Vec<String> {
    let mut all: Vec<_> = v.items(s).unwrap().into_iter().map(|i| v.read(s, i).unwrap().1.secret.clone()).collect();
    all.sort();
    all
}

/// A password unlock that also enrols.
fn enrolled(v: &mut Vault) -> (Session, Key<DeviceSecret>) {
    let mut r = v.begin_unlock().unwrap().run(BY_PASSWORD).unwrap();
    let secret = r.enroll_device(&OsEntropy).unwrap();
    (v.finish_unlock(r).unwrap(), secret)
}

#[test]
fn a_device_secret_opens_again_after_a_lock_and_sees_later_changes() {
    let bed = Bed::new();
    let mut v = bed.load();
    let (s, secret) = enrolled(&mut v);
    let item = add(&mut v, &s, "dummy");
    for _ in 0..2 {
        v.lock().unwrap();
        assert!(v.device_enrolled());
        assert_eq!(err(v.read(&s, item)), VaultError::SessionExpired);
        let s = v.unlock_device(&secret).unwrap();
        assert_eq!(secrets(&v, &s), ["dummy"]);
    }
}

#[test]
fn a_device_secret_is_useless_elsewhere_and_after_a_restart() {
    let (a, b) = (Bed::new(), Bed::new());
    let (mut va, mut vb) = (a.load(), b.load());
    assert_eq!(err(va.unlock_device(&Key::generate(&OsEntropy).unwrap())), VaultError::NotFound, "never enrolled");
    let (_, sa) = enrolled(&mut va);
    let (_, sb) = enrolled(&mut vb);
    assert_eq!(err(va.unlock_device(&sb)), VaultError::UnlockFailed);
    assert_eq!(err(va.unlock_device(&Key::generate(&OsEntropy).unwrap())), VaultError::UnlockFailed);
    va.unlock_device(&sa).unwrap();
    va.forget_device();
    assert_eq!(err(va.unlock_device(&sa)), VaultError::NotFound);
    drop(vb);
    assert_eq!(err(b.load().unlock_device(&sb)), VaultError::NotFound);
}

#[test]
fn a_device_unlock_grants_no_new_way_in() {
    let bed = Bed::new();
    let mut v = bed.load();
    let (_, secret) = enrolled(&mut v);
    let s = v.unlock_device(&secret).unwrap();
    // Everything that adds or copies a way in still asks for the password itself.
    let wrong = Credential::Password(OTHER);
    assert_eq!(err(v.prepare_recovery(&s, wrong)), VaultError::UnlockFailed);
    assert_eq!(err(v.prepare_rotation(&s, wrong)), VaultError::UnlockFailed);
    assert_eq!(err(v.backup(&s, &bed.0.path().join("b"), wrong)), VaultError::UnlockFailed);
}

#[test]
fn an_unlock_that_was_not_accepted_enrols_nothing() {
    let bed = Bed::new();
    let mut v = bed.load();
    let mut r = v.begin_unlock().unwrap().run(BY_PASSWORD).unwrap();
    let secret = r.enroll_device(&OsEntropy).unwrap();
    v.lock().unwrap();
    assert_eq!(err(v.finish_unlock(r)), VaultError::SessionExpired);
    assert!(!v.device_enrolled());
    assert_eq!(err(v.unlock_device(&secret)), VaultError::NotFound);
}

#[test]
fn every_change_of_the_ways_in_ends_the_enrolment() {
    let bed = Bed::new();
    let mut v = bed.load();

    // A plain password unlock.
    enrolled(&mut v);
    v.unlock(BY_PASSWORD).unwrap();
    assert!(!v.device_enrolled());

    // A new recovery code, and then its use.
    let (s, _) = enrolled(&mut v);
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    let code = Key::<RecoverySecret>::from_code(&code).unwrap();
    assert!(v.device_enrolled());
    assert!(v.confirm_recovery(&s, &new, &code).unwrap());
    assert!(!v.device_enrolled());
    enrolled(&mut v);
    let mut r = v.begin_unlock().unwrap().run(Credential::Recovery(&code)).unwrap();
    assert_eq!(err(r.enroll_device(&OsEntropy)), VaultError::UnlockFailed);
    v.finish_unlock(r).unwrap();
    assert!(!v.device_enrolled());

    // New keys.
    let (s, secret) = enrolled(&mut v);
    let (new, code) = v.prepare_rotation(&s, BY_PASSWORD).unwrap();
    assert!(v.rotate(&s, new, &Key::from_code(&code).unwrap(), OTHER).unwrap());
    assert_eq!(err(v.unlock_device(&secret)), VaultError::NotFound);
}

/// The device secret skips the password, not the comparison with the checkpoint.
#[test]
fn a_device_unlock_still_checks_the_checkpoint() {
    let bed = Bed::new();
    let mut v = bed.load();
    let (s, secret) = enrolled(&mut v);
    add(&mut v, &s, "dummy");
    let mut note = bed.note().load().unwrap().unwrap();
    note.head = Digest(random(&OsEntropy).unwrap());
    bed.note().save(&note).unwrap();
    assert_eq!(err(v.unlock_device(&secret)), VaultError::RollbackRejected);
    fs::remove_file(bed.0.path().join("checkpoint")).unwrap();
    assert_eq!(err(v.unlock_device(&secret)), VaultError::AnchorMissing);
}

fn listing(dir: &Path) -> Vec<(String, Vec<u8>)> {
    let mut all: Vec<_> = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap())
        .filter(|e| e.file_type().unwrap().is_file())
        .map(|e| (e.file_name().into_string().unwrap(), fs::read(e.path()).unwrap()))
        .filter(|(name, _)| !name.ends_with("-lock"))
        .collect();
    all.sort();
    all
}

#[test]
fn a_refused_vault_is_rescued_into_a_new_one_and_stays_untouched() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    add(&mut v, &s, "one");
    add(&mut v, &s, "two");
    assert_eq!(err(examine(&bed.db(), BY_PASSWORD)), VaultError::Busy, "not while it is in use");
    drop(v);
    fs::remove_file(bed.0.path().join("checkpoint")).unwrap();
    assert_eq!(err(bed.load().unlock(BY_PASSWORD)), VaultError::AnchorMissing);

    let before = listing(bed.0.path());
    assert_eq!(err(examine(&bed.db(), Credential::Password(OTHER))), VaultError::UnlockFailed);
    let found = examine(&bed.db(), BY_PASSWORD).unwrap();
    assert_eq!((found.items, found.sequence), (2, 2));

    let new = tempfile::tempdir().unwrap();
    let (db, note) = (new.path().join("vault.db"), new.path().join("checkpoint"));
    let mut stale = found.clone();
    stale.sequence += 1;
    let go = |shown: Found| rescue(&bed.db(), BY_PASSWORD, shown, &db, &mut FileCheckpoint::new(note.clone()), OTHER, &OsEntropy);
    assert_eq!(err(go(stale)), VaultError::RevisionConflict);
    go(found.clone()).unwrap();
    assert_eq!(err(go(found.clone())), VaultError::AlreadyExists);
    assert!(listing(bed.0.path()) == before, "the refused vault is only read");
    let names: Vec<_> = listing(new.path()).into_iter().map(|(n, _)| n).collect();
    assert_eq!(names, ["checkpoint", "vault.db"], "no copy stays behind");

    let mut v = Vault::load(&db, FileCheckpoint::new(note), Box::new(OsEntropy)).unwrap();
    assert_eq!(err(v.unlock(BY_PASSWORD)), VaultError::UnlockFailed, "new keys");
    let s = v.unlock(Credential::Password(OTHER)).unwrap();
    assert_eq!(secrets(&v, &s), ["one", "two"]);
    let origin = v.origin(&s).unwrap().unwrap();
    assert!(origin.head == found.head && origin.freshness == Freshness::Unknown);
}

#[test]
fn a_vault_with_no_readable_item_is_not_rescued() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    add(&mut v, &s, "one");
    drop(v);
    let c = rusqlite::Connection::open(bed.db()).unwrap();
    let biggest = "SELECT digest FROM objects ORDER BY length(envelope) DESC LIMIT 1";
    c.execute(&format!("UPDATE objects SET envelope = zeroblob(length(envelope)) WHERE digest = ({biggest})"), []).unwrap();
    drop(c);
    assert_eq!(err(examine(&bed.db(), BY_PASSWORD)), VaultError::IntegrityFailure);
    let names: Vec<_> = listing(bed.0.path()).into_iter().map(|(n, _)| n).collect();
    assert!(!names.iter().any(|n| n.starts_with("rescue-copy")));
}

/// Notes where the temporary copy lies while the new vault is being made.
struct Watching<'a>(&'a Path, &'a Path);
impl Entropy for Watching<'_> {
    fn fill(&self, out: &mut [u8]) -> Result<()> {
        assert!(self.0.join("rescue-copy").is_file() && !self.1.join("rescue-copy").exists());
        OsEntropy.fill(out)
    }
}

#[test]
fn a_copy_left_by_a_crash_is_cleared_by_the_next_rescue() {
    let bed = Bed::new();
    let old = bed.0.path();
    for name in ["rescue-copy", "rescue-copy-journal"] {
        fs::write(old.join(name), "left by a crash").unwrap();
    }
    let found = examine(&bed.db(), BY_PASSWORD).unwrap();
    fs::write(old.join("rescue-copy"), "left by a crash").unwrap();
    let new = tempfile::tempdir().unwrap();
    let mut note = FileCheckpoint::new(new.path().join("checkpoint"));
    let db = new.path().join("vault.db");
    rescue(&bed.db(), BY_PASSWORD, found, &db, &mut note, OTHER, &Watching(old, new.path())).unwrap();
    assert!(!listing(old).iter().any(|(n, _)| n.starts_with("rescue-copy")));
}

#[test]
fn a_damaged_item_does_not_keep_the_others_from_being_rescued() {
    for missing in [false, true] {
        let bed = Bed::new();
        let mut v = bed.load();
        let s = v.unlock(BY_PASSWORD).unwrap();
        add(&mut v, &s, "kept");
        let bad = add(&mut v, &s, &"x".repeat(5000));
        drop(v);
        let c = rusqlite::Connection::open(bed.db()).unwrap();
        let biggest = "SELECT digest FROM objects ORDER BY length(envelope) DESC LIMIT 1";
        let change = if missing { "DELETE FROM objects" } else { "UPDATE objects SET envelope = zeroblob(length(envelope))" };
        assert_eq!(c.execute(&format!("{change} WHERE digest = ({biggest})"), []).unwrap(), 1);
        drop(c);
        let found = examine(&bed.db(), BY_PASSWORD).unwrap();
        assert!(found.items == 1 && found.lost == [bad]);
        let new = tempfile::tempdir().unwrap();
        let (db, note) = (new.path().join("vault.db"), new.path().join("checkpoint"));
        let go = |shown: Found| rescue(&bed.db(), BY_PASSWORD, shown, &db, &mut FileCheckpoint::new(note.clone()), OTHER, &OsEntropy);
        assert_eq!(err(go(Found { lost: vec![], items: 2, ..found.clone() })), VaultError::RevisionConflict, "never fewer than shown");
        go(found).unwrap();
        let mut v = Vault::load(&db, FileCheckpoint::new(note), Box::new(OsEntropy)).unwrap();
        let s = v.unlock(Credential::Password(OTHER)).unwrap();
        assert_eq!(secrets(&v, &s), ["kept"]);
    }
}
