//! Attempts to break the vault. Every secret here is a dummy.

use rusqlite::{Connection, params};
use std::cell::Cell;
use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use vault_crypto::{Entropy, Key, OsEntropy, RecoverySecret, random};
use vault_format::{Field, Freshness, ItemKind, ItemPayload, Passkey, Site, Totp, TotpHash};
use vault_platform::{Checkpoint, CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, Status, Route, Session, create, restore, verify_backup, write_aside};
use vault_store::Store;
use vault_types::*;

type Vault<C> = vault_protocol::Vault<Store, C>;

const PASSWORD: &[u8] = b"dummy master password";
const BY_PASSWORD: Credential<'static> = Credential::Password(PASSWORD);

struct Bed {
    _dir: tempfile::TempDir,
    db: PathBuf,
    note: PathBuf,
}

impl Bed {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let bed = Self { db: dir.path().join("vault.db"), note: dir.path().join("checkpoint"), _dir: dir };
        create(&bed.db, &mut bed.checkpoint(), PASSWORD, &OsEntropy).unwrap();
        bed
    }
    fn checkpoint(&self) -> FileCheckpoint {
        FileCheckpoint::new(self.note.clone())
    }
    fn load(&self) -> Result<Vault<FileCheckpoint>> {
        Vault::load(&self.db, self.checkpoint(), Box::new(OsEntropy))
    }
    fn unlocked(&self) -> Result<(Vault<FileCheckpoint>, Session)> {
        let mut v = self.load()?;
        let s = v.unlock(BY_PASSWORD)?;
        Ok((v, s))
    }
    fn add(&self, secret: &str) -> ItemId {
        let (mut v, s) = self.unlocked().unwrap();
        let id = ItemId(id());
        v.put(&s, RequestId(self::id()), id, None, &login(secret)).unwrap();
        id
    }
    fn sql(&self, f: impl FnOnce(&Connection)) {
        f(&Connection::open(&self.db).unwrap());
    }
}

fn id() -> [u8; 16] {
    random(&OsEntropy).unwrap()
}

fn login(secret: &str) -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::Login, "dummy title");
    p.secret = secret.into();
    p
}

fn err<T>(r: Result<T>) -> VaultError {
    r.err().expect("must be refused")
}

#[test]
fn everything_survives_lock_and_reopen() {
    let bed = Bed::new();
    let item = ItemId(id());
    {
        let (mut v, s) = bed.unlocked().unwrap();
        let mut p = login("dummy-秘密");
        p.username = "dummy-user".into();
        p.totp = Some(Totp { seed: vec![0, 1, 255], hash: TotpHash::Sha256, digits: 8, period: 30 });
        p.fields.push(Field { name: "PIN".into(), value: "dummy-pin".into(), hidden: true });
        p.passkeys.push(passkey());
        p.urls = vec![Site::exact("https://example.test/login"), Site { url: "https://b.test".into(), whole_site: true }];
        p.notes = "line 1\nline 2".into();
        v.put(&s, RequestId(id()), item, None, &p).unwrap();
        v.lock().unwrap();
        assert_eq!(err(v.read(&s, item)), VaultError::SessionExpired);
    }
    let (v, s) = bed.unlocked().unwrap();
    let (_, p) = v.read(&s, item).unwrap();
    assert!(p.kind == ItemKind::Login && p.title == "dummy title" && p.username == "dummy-user");
    assert!(p.secret == "dummy-秘密" && p.notes == "line 1\nline 2");
    assert!(p.urls[0] == Site::exact("https://example.test/login") && p.urls[1].whole_site && p.urls.len() == 2);
    let t = p.totp.as_ref().unwrap();
    assert!(t.seed == [0, 1, 255] && (t.hash, t.digits, t.period) == (TotpHash::Sha256, 8, 30));
    assert!(p.fields.len() == 1 && p.fields[0].name == "PIN" && p.fields[0].value == "dummy-pin" && p.fields[0].hidden);
    let (k, want) = (&p.passkeys[0], passkey());
    assert!(p.passkeys.len() == 1 && k.rp_id == want.rp_id && k.credential_id == want.credential_id);
    assert!(k.user_handle == want.user_handle && k.user_name == want.user_name && k.private_key == want.private_key);
}

fn passkey() -> Passkey {
    Passkey {
        rp_id: "example.test".into(),
        credential_id: vec![7; 32],
        user_handle: vec![8; 16],
        user_name: "dummy-user".into(),
        private_key: [9; 32],
    }
}

#[test]
fn a_deleted_item_is_gone_and_leaves_nothing_behind() {
    let bed = Bed::new();
    let (keep, gone) = (bed.add("keep"), bed.add("gone"));
    let objects = |bed: &Bed| {
        let mut all: Vec<Vec<u8>> = Vec::new();
        bed.sql(|c| {
            let mut q = c.prepare("SELECT envelope FROM objects").unwrap();
            all = q.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect();
        });
        all
    };
    let before = objects(&bed);
    let request = RequestId(id());
    let (mut v, s) = bed.unlocked().unwrap();
    let (base, _) = v.read(&s, gone).unwrap();
    assert_eq!(err(v.delete(&s, request, gone, RevisionId(id()))), VaultError::RevisionConflict);
    assert_eq!(err(v.delete(&s, request, ItemId(id()), base)), VaultError::NotFound);
    let done = v.delete(&s, request, gone, base).unwrap();
    assert!(done.anchored);
    assert_eq!(v.delete(&s, request, gone, base).unwrap(), done, "a retry is recognised");
    assert_eq!(err(v.put(&s, request, gone, None, &login("x"))), VaultError::RequestIdReused);
    assert_eq!(err(v.put(&s, RequestId(id()), gone, Some(base), &login("x"))), VaultError::RevisionConflict);
    assert_eq!(err(v.read(&s, gone)), VaultError::NotFound);
    drop(v);
    let (v, s) = bed.unlocked().unwrap();
    assert_eq!(v.items(&s).unwrap(), [keep]);
    assert!(v.read(&s, keep).unwrap().1.secret == "keep");
    drop(v);
    // Both envelopes of the deleted item are gone from the file itself. Old lists hold no secrets.
    let after = objects(&bed);
    let file = fs::read(&bed.db).unwrap();
    let removed: Vec<_> = before.iter().filter(|o| !after.contains(o)).collect();
    assert_eq!(removed.len(), 2);
    for o in removed {
        let part = &o[o.len() - 40..];
        assert!(!file.windows(part.len()).any(|w| w == part));
    }
}

#[test]
fn many_items_are_added_together_or_not_at_all() {
    let bed = Bed::new();
    bed.add("before");
    let (mut v, s) = bed.unlocked().unwrap();
    let request = RequestId(id());
    let mut many: Vec<_> = (0..300).map(|n| login(&n.to_string())).collect();
    many[299].title = "x".repeat(limits::SHORT_FIELD + 1);
    assert_eq!(err(v.add_all(&s, request, &many)), VaultError::ResourceLimit);
    assert_eq!(v.items(&s).unwrap().len(), 1);
    many[299].title.truncate(5);
    assert!(v.add_all(&s, request, &many).unwrap());
    assert!(v.add_all(&s, request, &many).unwrap(), "a retry adds nothing");
    assert_eq!(err(v.add_all(&s, request, &many[1..])), VaultError::RequestIdReused);
    assert!(v.add_all(&s, RequestId(id()), &[] as &[ItemPayload]).unwrap());
    drop(v);
    let (v, s) = bed.unlocked().unwrap();
    let mut got: Vec<_> = v.items(&s).unwrap().iter().filter_map(|i| v.read(&s, *i).unwrap().1.secret.parse::<u32>().ok()).collect();
    got.sort_unstable();
    assert!(got.into_iter().eq(0..300));
}

#[test]
fn changes_from_elsewhere_come_in_all_at_once_or_not_at_all() {
    let bed = Bed::new();
    let (kept, gone) = (bed.add("one"), bed.add("two"));
    let (mut v, s) = bed.unlocked().unwrap();
    let base = |v: &Vault<_>, i| Some(v.revision(&s, i).unwrap());
    let (new, stale) = (ItemId([7; 16]), Some(RevisionId([7; 16])));
    let (k, g) = (base(&v, kept), base(&v, gone));
    for (bad, want) in [
        ((gone, stale, None), VaultError::RevisionConflict),
        ((gone, None, Some(login("x"))), VaultError::RevisionConflict),
        ((ItemId([8; 16]), None, None), VaultError::NotFound),
        ((kept, k, None), VaultError::RevisionConflict), // named twice
    ] {
        let all = [(kept, k, Some(login("changed"))), (new, None, Some(login("new"))), bad];
        assert_eq!(err(v.bring(&s, &all)), want);
        assert_eq!(v.read(&s, kept).unwrap().1.secret, "one");
        assert_eq!(v.items(&s).unwrap().len(), 2);
    }
    let before = v.sequence(&s).unwrap();
    assert!(v.bring(&s, &[]).unwrap());
    assert!(v.bring(&s, &[(kept, k, Some(login("changed"))), (new, None, Some(login("new"))), (gone, g, None)]).unwrap());
    assert_eq!(v.sequence(&s).unwrap(), before + 1);
    drop(v);
    let (v, s) = bed.unlocked().unwrap();
    assert_eq!(v.items(&s).unwrap().into_iter().collect::<std::collections::BTreeSet<_>>(), [kept, new].into());
    assert_eq!((v.read(&s, kept).unwrap().1.secret.as_str(), v.read(&s, new).unwrap().1.secret.as_str()), ("changed", "new"));
}

#[test]
fn putting_a_deleted_item_back_is_noticed() {
    let bed = Bed::new();
    let item = bed.add("dummy");
    let old = fs::read(&bed.db).unwrap();
    let (mut v, s) = bed.unlocked().unwrap();
    let (base, _) = v.read(&s, item).unwrap();
    v.delete(&s, RequestId(id()), item, base).unwrap();
    drop(v);
    fs::write(&bed.db, old).unwrap();
    assert_eq!(err(bed.unlocked()), VaultError::RollbackRejected);
}

#[test]
fn wrong_password_is_refused() {
    let bed = Bed::new();
    assert_eq!(err(bed.load().unwrap().unlock(Credential::Password(b"wrong"))), VaultError::UnlockFailed);
}

#[test]
fn old_foreign_and_stale_sessions_are_refused() {
    let (a, b) = (Bed::new(), Bed::new());
    let (mut va, old) = a.unlocked().unwrap();
    let (vb, _sb) = b.unlocked().unwrap();
    assert_eq!(err(vb.items(&old)), VaultError::SessionExpired);
    let new = va.unlock(BY_PASSWORD).unwrap();
    assert_eq!(err(va.items(&old)), VaultError::SessionExpired);
    assert!(va.items(&new).is_ok());
}

#[test]
fn locking_during_the_password_step_cancels_the_unlock() {
    let bed = Bed::new();
    let mut v = bed.load().unwrap();
    let attempt = v.begin_unlock().unwrap();
    let worker = std::thread::spawn(move || attempt.run(BY_PASSWORD));
    v.lock().unwrap();
    let late = worker.join().unwrap().unwrap();
    assert_eq!(err(v.finish_unlock(late)), VaultError::SessionExpired);
}

#[test]
fn edits_need_the_current_revision_and_retries_do_not_duplicate() {
    let bed = Bed::new();
    let (mut v, s) = bed.unlocked().unwrap();
    let (item, r1, r2) = (ItemId(id()), RequestId(id()), RequestId(id()));
    let first = v.put(&s, r1, item, None, &login("one")).unwrap();
    assert_eq!(v.put(&s, r1, item, None, &login("one")).unwrap(), first);
    assert_eq!(err(v.put(&s, r1, item, None, &login("other"))), VaultError::RequestIdReused);
    assert_eq!(err(v.put(&s, RequestId(id()), item, None, &login("x"))), VaultError::RevisionConflict);
    let second = v.put(&s, r2, item, Some(first.revision), &login("two")).unwrap();
    assert_eq!(err(v.put(&s, RequestId(id()), item, Some(first.revision), &login("x"))), VaultError::RevisionConflict);
    assert!(v.read(&s, item).unwrap().1.secret == "two");
    drop(v);
    // The receipt is stored, so a retry after a restart is recognised too.
    let (mut v, s) = bed.unlocked().unwrap();
    assert_eq!(v.put(&s, r2, item, Some(first.revision), &login("two")).unwrap(), second);
}

#[test]
fn unreferenced_objects_are_removed() {
    let bed = Bed::new();
    let (mut v, s) = bed.unlocked().unwrap();
    let item = ItemId(id());
    let mut base = None;
    for i in 0..9 {
        base = Some(v.put(&s, RequestId(id()), item, base, &login(&i.to_string())).unwrap().revision);
    }
    drop(v);
    // item key, current version, current list, and four earlier lists as proof of succession
    bed.sql(|c| assert_eq!(c.query_row("SELECT count(*) FROM objects", [], |r| r.get::<_, i64>(0)).unwrap(), 7));
    bed.unlocked().unwrap();
}

#[test]
fn a_changed_byte_in_any_stored_value_is_noticed() {
    let bed = Bed::new();
    let item = bed.add("dummy");
    let clean = fs::read(&bed.db).unwrap();
    let mut objects: Vec<(Vec<u8>, Vec<u8>)> = Vec::new();
    bed.sql(|c| {
        let mut q = c.prepare("SELECT digest, envelope FROM objects").unwrap();
        objects = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|r| r.unwrap()).collect();
    });
    let read = || bed.unlocked().and_then(|(v, s)| v.read(&s, item).map(|_| ()));
    let mut current = 0;
    for (digest, envelope) in &objects {
        let changes = [0, envelope.len() / 3, envelope.len() / 2, envelope.len() - 1].map(|i| {
            let mut e = envelope.clone();
            e[i] ^= 1;
            bed.sql(|c| assert_eq!(c.execute("UPDATE objects SET envelope = ?1 WHERE digest = ?2", params![e, digest]).unwrap(), 1));
            let r = read();
            fs::write(&bed.db, &clean).unwrap();
            r.is_err()
        });
        // The superseded list is kept only as history and is not consulted while the checkpoint matches.
        assert!(changes == [true; 4] || changes == [false; 4]);
        current += usize::from(changes[0]);
    }
    assert_eq!((objects.len(), current), (4, 3));
    let mut b: Vec<u8> = Vec::new();
    bed.sql(|c| b = c.query_row("SELECT bootstrap FROM vault", [], |r| r.get(0)).unwrap());
    for i in 0..b.len() {
        // Most of these fail before the slow password step.
        if i % 16 != 0 && i != b.len() - 1 {
            continue;
        }
        let mut x = b.clone();
        x[i] ^= 1;
        bed.sql(|c| assert_eq!(c.execute("UPDATE vault SET bootstrap = ?1", [x]).unwrap(), 1));
        assert!(read().is_err(), "bootstrap byte {i}");
    }
    fs::write(&bed.db, &clean).unwrap();
    read().unwrap();
}

#[test]
fn swapping_two_items_is_noticed() {
    let bed = Bed::new();
    let (a, b) = (bed.add("dummy-a"), bed.add("dummy-b"));
    bed.sql(|c| {
        // The two item versions are the envelopes of equal length above the size of a wrapped key.
        let mut q = c.prepare("SELECT digest, envelope FROM objects ORDER BY length(envelope)").unwrap();
        let rows: Vec<(Vec<u8>, Vec<u8>)> =
            q.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).unwrap().map(|r| r.unwrap()).collect();
        let pair: Vec<_> = rows.windows(2).rfind(|w| w[0].1.len() == w[1].1.len()).unwrap().to_vec();
        for (d, e) in [(&pair[0].0, &pair[1].1), (&pair[1].0, &pair[0].1)] {
            c.execute("UPDATE objects SET envelope = ?1 WHERE digest = ?2", params![e, d]).unwrap();
        }
    });
    let (v, s) = bed.unlocked().unwrap();
    assert_eq!(err(v.read(&s, a)), VaultError::IntegrityFailure);
    assert_eq!(err(v.read(&s, b)), VaultError::IntegrityFailure);
}

#[test]
fn an_older_copy_of_the_database_is_refused() {
    let bed = Bed::new();
    bed.add("old");
    let old = fs::read(&bed.db).unwrap();
    bed.add("new");
    fs::write(&bed.db, old).unwrap();
    assert_eq!(err(bed.unlocked()), VaultError::RollbackRejected);
}

#[test]
fn vanished_checkpoint_saves_are_survived_up_to_the_limit() {
    let bed = Bed::new();
    let item = bed.add("0");
    for lost in 1..=5 {
        let note = fs::read(&bed.note).unwrap();
        for n in 1..=lost {
            // Every write is a restart, so the history has to be found again each time.
            let (mut v, s) = bed.unlocked().unwrap();
            let (base, _) = v.read(&s, item).unwrap();
            assert!(v.put(&s, RequestId(id()), item, Some(base), &login(&n.to_string())).unwrap().anchored);
        }
        fs::write(&bed.note, note).unwrap();
        if lost > 4 {
            assert_eq!(err(bed.unlocked()), VaultError::RollbackRejected);
            continue;
        }
        let (v, s) = bed.unlocked().unwrap();
        assert_eq!(v.status(&s).unwrap(), Status::Normal);
        assert!(v.read(&s, item).unwrap().1.secret == lost.to_string());
    }
}

#[test]
fn another_vault_and_a_missing_checkpoint_are_refused() {
    let (a, b) = (Bed::new(), Bed::new());
    fs::copy(&b.db, &a.db).unwrap();
    assert_eq!(err(a.unlocked()), VaultError::IntegrityFailure);
    fs::remove_file(&b.note).unwrap();
    assert_eq!(err(b.unlocked()), VaultError::AnchorMissing);
}

#[test]
fn a_database_with_extra_contents_is_refused() {
    let bed = Bed::new();
    bed.sql(|c| c.execute_batch("CREATE TRIGGER t AFTER UPDATE ON vault BEGIN DELETE FROM objects; END").unwrap());
    assert_eq!(err(bed.load()), VaultError::IntegrityFailure);
}

/// A checkpoint that can be told to fail.
struct Flaky(FileCheckpoint, Rc<Cell<bool>>);
impl CheckpointStore for Flaky {
    fn load(&self) -> Result<Option<Checkpoint>> {
        self.0.load()
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        if self.1.get() { Err(VaultError::Storage) } else { self.0.save(c) }
    }
}

#[test]
fn a_failed_checkpoint_reports_saved_and_pauses_writes() {
    let bed = Bed::new();
    let broken = Rc::new(Cell::new(false));
    let mut v = Vault::load(&bed.db, Flaky(bed.checkpoint(), broken.clone()), Box::new(OsEntropy)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    broken.set(true);
    let item = ItemId(id());
    assert!(!v.put(&s, RequestId(id()), item, None, &login("dummy")).unwrap().anchored);
    assert_eq!(err(v.put(&s, RequestId(id()), ItemId(id()), None, &login("x"))), VaultError::AnchorPending);
    drop(v);
    // After a restart the newer database is recognised as a true successor and catches up.
    let (mut v, s) = bed.unlocked().unwrap();
    assert!(v.read(&s, item).unwrap().1.secret == "dummy");
    assert!(v.put(&s, RequestId(id()), ItemId(id()), None, &login("y")).unwrap().anchored);
}

/// Fails the save that would mark creation as finished.
struct StopsAfterFirst(FileCheckpoint, u8);
impl CheckpointStore for StopsAfterFirst {
    fn load(&self) -> Result<Option<Checkpoint>> {
        self.0.load()
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        self.1 += 1;
        if self.1 > 1 { Err(VaultError::Storage) } else { self.0.save(c) }
    }
}

#[test]
fn interrupted_creation_resumes_without_replacing_the_vault() {
    let dir = tempfile::tempdir().unwrap();
    let (db, note) = (dir.path().join("vault.db"), dir.path().join("checkpoint"));
    let file = || FileCheckpoint::new(note.clone());
    assert!(create(&db, &mut StopsAfterFirst(file(), 0), PASSWORD, &OsEntropy).is_err());
    let placed = fs::read(&db).unwrap();
    assert_eq!(err(create(&db, &mut file(), PASSWORD, &OsEntropy)), VaultError::AlreadyExists);
    assert!(fs::read(&db).unwrap() == placed);
    Vault::load(&db, file(), Box::new(OsEntropy)).unwrap().unlock(BY_PASSWORD).unwrap();
    assert!(file().load().unwrap().unwrap().established);
}

#[test]
fn a_lost_database_is_not_silently_recreated() {
    let bed = Bed::new();
    fs::remove_file(&bed.db).unwrap();
    assert_eq!(err(create(&bed.db, &mut bed.checkpoint(), PASSWORD, &OsEntropy)), VaultError::AlreadyExists);
}

struct SendFlag(std::sync::Arc<std::sync::atomic::AtomicBool>);
impl Entropy for SendFlag {
    fn fill(&self, out: &mut [u8]) -> Result<()> {
        if self.0.load(std::sync::atomic::Ordering::SeqCst) { Err(VaultError::RandomUnavailable) } else { OsEntropy.fill(out) }
    }
}

#[test]
fn a_failed_random_generator_writes_nothing() {
    let bed = Bed::new();
    let flag = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let mut v = Vault::load(&bed.db, bed.checkpoint(), Box::new(SendFlag(flag.clone()))).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    flag.store(true, std::sync::atomic::Ordering::SeqCst);
    assert_eq!(err(v.put(&s, RequestId(id()), ItemId(id()), None, &login("x"))), VaultError::RandomUnavailable);
    assert!(v.items(&s).unwrap().is_empty());
}

#[test]
fn only_one_process_can_hold_the_vault() {
    let bed = Bed::new();
    let (mut v, s) = bed.unlocked().unwrap();
    v.put(&s, RequestId(id()), ItemId(id()), None, &login("x")).unwrap();
    assert_eq!(err(bed.load()), VaultError::Busy);
}

#[test]
fn files_are_private_to_the_user() {
    use std::os::unix::fs::PermissionsExt;
    let bed = Bed::new();
    let mode = |p: &Path| fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!((mode(&bed.db), mode(&bed.note)), (0o600, 0o600));
}

/// Sets up recovery the way a user would and returns the written-down code.
fn enrol(bed: &Bed) -> Key<RecoverySecret> {
    let (mut v, s) = bed.unlocked().unwrap();
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    let typed = Key::from_code(&code).unwrap();
    assert!(v.confirm_recovery(&s, &new, &typed).unwrap());
    typed
}

#[test]
fn a_recovery_code_opens_the_vault_only_after_it_was_typed_back() {
    let bed = Bed::new();
    let item = bed.add("dummy");
    let stranger: Key<RecoverySecret> = Key::generate(&OsEntropy).unwrap();
    let (mut v, s) = bed.unlocked().unwrap();
    assert_eq!(err(v.prepare_recovery(&s, Credential::Password(b"wrong"))), VaultError::UnlockFailed);
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    let code = Key::from_code(&code).unwrap();
    assert_eq!(err(v.confirm_recovery(&s, &new, &stranger)), VaultError::UnlockFailed);
    drop(v);
    let by_code = Credential::Recovery(&code);
    assert_eq!(err(bed.load().unwrap().unlock(by_code)), VaultError::RecoveryNotConfigured);

    let code = enrol(&bed);
    let mut v = bed.load().unwrap();
    assert_eq!(err(v.unlock(Credential::Recovery(&stranger))), VaultError::UnlockFailed);
    let s = v.unlock(Credential::Recovery(&code)).unwrap();
    assert!(v.read(&s, item).unwrap().1.secret == "dummy");
    drop(v);
    bed.unlocked().unwrap(); // the password still works
}

#[test]
fn a_new_code_replaces_the_old_one_and_a_stale_setup_is_refused() {
    let bed = Bed::new();
    let first = enrol(&bed);
    let second = enrol(&bed);
    assert_eq!(err(bed.load().unwrap().unlock(Credential::Recovery(&first))), VaultError::UnlockFailed);
    bed.load().unwrap().unlock(Credential::Recovery(&second)).unwrap();
    let (mut v, s) = bed.unlocked().unwrap();
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert_eq!(err(v.confirm_recovery(&s, &new, &Key::from_code(&code).unwrap())), VaultError::SessionExpired);
}

fn secrets(v: &Vault<FileCheckpoint>, s: &Session) -> Vec<String> {
    let mut all: Vec<_> = v.items(s).unwrap().iter().map(|i| v.read(s, *i).unwrap().1.secret.clone()).collect();
    all.sort();
    all
}

#[test]
fn a_backup_restores_everything_by_either_route_into_an_unrelated_vault() {
    let bed = Bed::new();
    let items = [bed.add("dummy-a"), bed.add("dummy-b")];
    let code = enrol(&bed);
    let file = bed.db.with_file_name("backup");
    let before = {
        let (v, s) = bed.unlocked().unwrap();
        let r = v.backup(&s, &file, BY_PASSWORD).unwrap();
        assert_eq!((r.items, r.route, r.freshness), (2, Route::Password, Freshness::MatchesKnown));
        assert_eq!(err(v.backup(&s, &file, BY_PASSWORD)), VaultError::AlreadyExists);
        fs::read(&file).unwrap()
    };
    for (credential, route) in [(BY_PASSWORD, Route::Password), (Credential::Recovery(&code), Route::Recovery)] {
        let dir = tempfile::tempdir().unwrap();
        let new = Bed { db: dir.path().join("vault.db"), note: dir.path().join("checkpoint"), _dir: dir };
        let r = restore(&file, credential, None, &new.db, &mut new.checkpoint(), b"another dummy", &OsEntropy).unwrap();
        assert_eq!((r.items, r.route, r.freshness), (2, route, Freshness::Unknown));
        let mut v = new.load().unwrap();
        assert_eq!(err(v.unlock(BY_PASSWORD)), VaultError::UnlockFailed);
        assert_eq!(err(v.unlock(Credential::Recovery(&code))), VaultError::RecoveryNotConfigured);
        let s = v.unlock(Credential::Password(b"another dummy")).unwrap();
        assert_eq!(secrets(&v, &s), ["dummy-a", "dummy-b"]);
        assert!(v.items(&s).unwrap().iter().all(|i| !items.contains(i)));
        let origin = v.origin(&s).unwrap().unwrap();
        assert!(origin.commit == r.commit && origin.freshness == Freshness::Unknown);
    }
    assert!(fs::read(&file).unwrap() == before, "restoring must not touch the backup");
    assert_eq!(files_in(file.parent().unwrap()), ["backup", "checkpoint", "vault.db"]);
}

#[test]
fn an_old_backup_is_labelled_and_never_called_current() {
    let bed = Bed::new();
    bed.add("one");
    let file = bed.db.with_file_name("backup");
    let known = || bed.checkpoint().load().unwrap().unwrap();
    {
        let (v, s) = bed.unlocked().unwrap();
        v.backup(&s, &file, BY_PASSWORD).unwrap();
    }
    assert_eq!(verify_backup(&file, BY_PASSWORD, Some(&known())).unwrap().freshness, Freshness::MatchesKnown);
    bed.add("two");
    assert_eq!(verify_backup(&file, BY_PASSWORD, Some(&known())).unwrap().freshness, Freshness::DiffersFromKnown);
    assert_eq!(verify_backup(&file, BY_PASSWORD, None).unwrap().freshness, Freshness::Unknown);
}

#[test]
fn a_damaged_backup_is_refused_whole_and_leaves_nothing_behind() {
    let bed = Bed::new();
    bed.add("dummy-a");
    bed.add("dummy-b");
    let code = enrol(&bed);
    let (file, bad) = (bed.db.with_file_name("backup"), bed.db.with_file_name("bad"));
    {
        let (v, s) = bed.unlocked().unwrap();
        v.backup(&s, &file, BY_PASSWORD).unwrap();
    }
    let good = fs::read(&file).unwrap();
    // The code route skips the slow password step, so every single byte can be tried.
    let by_code = Credential::Recovery(&code);
    let check = |b: &[u8]| {
        fs::write(&bad, b).unwrap();
        verify_backup(&bad, by_code, None)
    };
    check(&good).unwrap();
    for i in 0..good.len() {
        let mut b = good.clone();
        b[i] ^= 1;
        assert!(check(&b).is_err(), "changed byte {i} of {}", good.len());
    }
    for n in (0..good.len()).step_by(13) {
        assert!(check(&good[..n]).is_err(), "cut at {n}");
    }
    assert!(check(&[&good[..], &[0]].concat()).is_err());

    // Whole frames removed, repeated or reordered
    let mut frames = Vec::new();
    let mut at = 0;
    while at < good.len() {
        let n = 4 + u32::from_be_bytes(good[at..at + 4].try_into().unwrap()) as usize;
        frames.push(&good[at..at + n]);
        at += n;
    }
    assert_eq!(frames.len(), 3 + 2 * 2);
    for i in 0..frames.len() {
        let mut f = frames.clone();
        f.remove(i);
        assert!(check(&f.concat()).is_err());
        f = frames.clone();
        f.insert(i, frames[i]);
        assert!(check(&f.concat()).is_err());
        for j in 0..i {
            f = frames.clone();
            f.swap(i, j);
            assert!(check(&f.concat()).is_err());
        }
    }

    // A failure on the very last item must not leave a partly restored vault.
    let mut b = good.clone();
    *b.last_mut().unwrap() ^= 1;
    fs::write(&bad, b).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("vault.db");
    let mut note = FileCheckpoint::new(dir.path().join("checkpoint"));
    assert!(restore(&bad, by_code, None, &target, &mut note, PASSWORD, &OsEntropy).is_err());
    assert_eq!(files_in(dir.path()), [""; 0]);
}

#[test]
fn a_huge_claimed_length_is_refused_without_allocating() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("bad");
    fs::write(&file, u32::MAX.to_be_bytes()).unwrap();
    assert!(verify_backup(&file, BY_PASSWORD, None).is_err());
}

#[test]
fn restoring_never_overwrites_a_vault() {
    let bed = Bed::new();
    bed.add("dummy");
    let file = bed.db.with_file_name("backup");
    {
        let (v, s) = bed.unlocked().unwrap();
        v.backup(&s, &file, BY_PASSWORD).unwrap();
    }
    let before = fs::read(&bed.db).unwrap();
    let r = restore(&file, BY_PASSWORD, None, &bed.db, &mut bed.checkpoint(), PASSWORD, &OsEntropy);
    assert_eq!(err(r), VaultError::AlreadyExists);
    assert!(fs::read(&bed.db).unwrap() == before);
}

#[test]
fn stored_size_does_not_reveal_secret_length() {
    let bed = Bed::new();
    bed.add("x");
    bed.add(&"x".repeat(500));
    bed.sql(|c| {
        let n: i64 = c
            .query_row("SELECT count(DISTINCT length(envelope)) FROM objects WHERE length(envelope) > 1024", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 1);
    });
}

const NEW_PASSWORD: &[u8] = b"another dummy password";

/// Replaces every key the way a user would.
fn rotate<C: CheckpointStore>(v: &mut Vault<C>, s: &Session, by: Credential<'_>) -> (Result<bool>, Key<RecoverySecret>) {
    let (new, code) = v.prepare_rotation(s, by).unwrap();
    let typed = Key::from_code(&code).unwrap();
    (v.rotate(s, new, &typed, NEW_PASSWORD), typed)
}

/// Every stored value, plus the bootstrap.
fn stored(db: &Path) -> Vec<Vec<u8>> {
    let c = Connection::open(db).unwrap();
    let mut q = c.prepare("SELECT envelope FROM objects UNION ALL SELECT bootstrap FROM vault").unwrap();
    q.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect()
}

/// How many 24-byte pieces of `values` occur in `file`. Random ciphertext never matches by chance.
fn leftovers(file: &[u8], values: &[Vec<u8>]) -> usize {
    // Skip each envelope's start: it holds format numbers and identifiers, which may repeat.
    let pieces: std::collections::HashSet<&[u8]> =
        values.iter().flat_map(|v| v[v.len().min(200)..].as_chunks::<24>().0).map(|c| &c[..]).collect();
    file.windows(24).filter(|w| pieces.contains(w)).count()
}

#[test]
fn replacing_the_keys_keeps_the_contents_and_retires_everything_old() {
    let bed = Bed::new();
    let old_code = enrol(&bed);
    for n in 0..40 {
        bed.add(&format!("dummy {n}"));
    }
    let edited = bed.add("before the edit");
    let mut history = stored(&bed.db);
    let (mut v, s) = bed.unlocked().unwrap();
    let (base, _) = v.read(&s, edited).unwrap();
    v.put(&s, RequestId(id()), edited, Some(base), &login("after the edit")).unwrap();
    drop(v);
    // An object nobody refers to must not be carried along either.
    bed.sql(|c| {
        c.execute("INSERT INTO objects VALUES (?1, ?2)", params![[7u8; 32], vec![0xA5u8; 900]]).unwrap();
    });
    history.extend(stored(&bed.db));
    let old_file = fs::read(&bed.db).unwrap();
    assert!(leftovers(&old_file, &history) > 1000, "the search must be able to find something");

    let (mut v, s) = bed.unlocked().unwrap();
    let (items, before) = (v.items(&s).unwrap(), secrets(&v, &s));
    let backup = bed.db.with_file_name("backup");
    v.backup(&s, &backup, BY_PASSWORD).unwrap();
    let (done, code) = rotate(&mut v, &s, BY_PASSWORD);
    assert!(done.unwrap());
    assert_eq!(err(v.items(&s)), VaultError::SessionExpired);
    // The same running vault works on with the new file, and saves to it.
    let s = v.unlock(Credential::Password(NEW_PASSWORD)).unwrap();
    assert!(v.items(&s).unwrap() == items && secrets(&v, &s) == before);
    assert!(v.put(&s, RequestId(id()), ItemId(id()), None, &login("later")).unwrap().anchored);
    drop(v);

    let new_file = fs::read(&bed.db).unwrap();
    assert_eq!(leftovers(&new_file, &history), 0, "old ciphertext is still in the file");
    assert!(!new_file.windows(24).any(|w| w == [0xA5; 24]));
    assert_eq!(files(&bed), ["backup", "checkpoint", "vault.db"]);
    // Nor in anything beside it, once the owner has replaced the backup.
    fs::rename(&backup, bed.db.with_file_name("elsewhere")).unwrap();
    let elsewhere = tempfile::tempdir().unwrap();
    let backup = elsewhere.path().join("backup");
    fs::rename(bed.db.with_file_name("elsewhere"), &backup).unwrap();
    assert_eq!(leftovers(&whole_folder(&bed), &history), 0);
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(fs::metadata(&bed.db).unwrap().permissions().mode() & 0o777, 0o600);
    }

    for old in [BY_PASSWORD, Credential::Recovery(&old_code)] {
        assert_eq!(err(bed.load().unwrap().unlock(old)), VaultError::UnlockFailed);
    }
    bed.load().unwrap().unlock(Credential::Recovery(&code)).unwrap();
    // Neither the old file nor the old slots inside the new file are accepted.
    let old_slots = stored_bootstrap(&bed.db, None);
    fs::write(&bed.db, &old_file).unwrap();
    assert_eq!(err(bed.unlocked()), VaultError::IntegrityFailure);
    let mixed = stored_bootstrap(&bed.db, None);
    fs::write(&bed.db, &new_file).unwrap();
    stored_bootstrap(&bed.db, Some(&mixed));
    assert_eq!(err(bed.unlocked()), VaultError::IntegrityFailure);
    stored_bootstrap(&bed.db, Some(&old_slots));
    bed.load().unwrap().unlock(Credential::Password(NEW_PASSWORD)).unwrap();
    // Backups cannot be recalled: an old one still opens with the old password.
    verify_backup(&backup, BY_PASSWORD, None).unwrap();
}

fn stored_bootstrap(db: &Path, set: Option<&[u8]>) -> Vec<u8> {
    let c = Connection::open(db).unwrap();
    if let Some(b) = set {
        c.execute("UPDATE vault SET bootstrap = ?1", [b]).unwrap();
    }
    c.query_row("SELECT bootstrap FROM vault", [], |r| r.get(0)).unwrap()
}

#[test]
fn deleted_ciphertext_does_not_linger_in_the_file() {
    let bed = Bed::new();
    let items: Vec<_> = (0..30).map(|n| bed.add(&format!("first {n}"))).collect();
    let old = stored(&bed.db);
    let (mut v, s) = bed.unlocked().unwrap();
    for item in items {
        let (base, _) = v.read(&s, item).unwrap();
        v.put(&s, RequestId(id()), item, Some(base), &login("second")).unwrap();
    }
    drop(v);
    let kept = stored(&bed.db);
    let gone: Vec<_> = old.into_iter().filter(|o| !kept.contains(o)).collect();
    assert!(gone.len() >= 30);
    assert_eq!(leftovers(&fs::read(&bed.db).unwrap(), &gone), 0);
}

#[test]
fn a_replacement_that_cannot_help_or_was_not_confirmed_changes_nothing() {
    let bed = Bed::new();
    bed.add("dummy");
    let (file, note) = (fs::read(&bed.db).unwrap(), fs::read(&bed.note).unwrap());
    let (mut v, s) = bed.unlocked().unwrap();
    assert_eq!(err(v.prepare_rotation(&s, Credential::Password(b"wrong"))), VaultError::UnlockFailed);
    let (new, code) = v.prepare_rotation(&s, BY_PASSWORD).unwrap();
    let typed = Key::from_code(&code).unwrap();
    assert_eq!(err(v.rotate(&s, new, &typed, PASSWORD)), VaultError::PasswordReused);
    let (new, _) = v.prepare_rotation(&s, BY_PASSWORD).unwrap();
    assert_eq!(err(v.rotate(&s, new, &typed, NEW_PASSWORD)), VaultError::CodeMistyped);
    let (new, _) = v.prepare_rotation(&s, BY_PASSWORD).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert_eq!(err(v.rotate(&s, new, &typed, NEW_PASSWORD)), VaultError::SessionExpired);
    drop(v);
    assert!(fs::read(&bed.db).unwrap() == file && fs::read(&bed.note).unwrap() == note);
    assert_eq!(files(&bed), ["checkpoint", "vault.db"]);
}

#[test]
fn damage_found_while_replacing_leaves_the_old_vault() {
    let bed = Bed::new();
    bed.add("one");
    bed.add("two");
    let good = fs::read(&bed.db).unwrap();
    let digests: Vec<Vec<u8>> = {
        let c = Connection::open(&bed.db).unwrap();
        let mut q = c.prepare("SELECT digest FROM objects").unwrap();
        q.query_map([], |r| r.get(0)).unwrap().map(|r| r.unwrap()).collect()
    };
    let mut reached = 0;
    for d in &digests {
        fs::write(&bed.db, &good).unwrap();
        bed.sql(|c| {
            let mut e: Vec<u8> = c.query_row("SELECT envelope FROM objects WHERE digest = ?1", [d], |r| r.get(0)).unwrap();
            *e.last_mut().unwrap() ^= 1;
            c.execute("UPDATE objects SET envelope = ?1 WHERE digest = ?2", params![e, d]).unwrap();
        });
        let before = fs::read(&bed.db).unwrap();
        // The current manifest is refused at unlock; the previous one is no longer read.
        let Ok((mut v, s)) = bed.unlocked() else { continue };
        let intact = v.items(&s).unwrap().iter().all(|i| v.read(&s, *i).is_ok());
        if intact {
            continue;
        }
        reached += 1;
        assert_eq!(err(rotate(&mut v, &s, BY_PASSWORD).0), VaultError::IntegrityFailure);
        drop(v);
        assert!(fs::read(&bed.db).unwrap() == before);
        assert_eq!(files(&bed), ["checkpoint", "vault.db"]);
    }
    assert_eq!(reached, 4, "both keys and both versions");
}

/// Fails the `.1`th save from now on, once.
struct FailsAt(FileCheckpoint, Rc<Cell<u32>>);
impl CheckpointStore for FailsAt {
    fn load(&self) -> Result<Option<Checkpoint>> {
        self.0.load()
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        self.1.set(self.1.get().wrapping_sub(1));
        if self.1.get() == 0 { Err(VaultError::Storage) } else { self.0.save(c) }
    }
}

#[test]
fn putting_the_old_vault_back_midway_is_reported_and_blocks_saving() {
    let bed = Bed::new();
    let item = bed.add("dummy");
    let old_file = fs::read(&bed.db).unwrap();
    let fail = Rc::new(Cell::new(0));
    let mut v = Vault::load(&bed.db, FailsAt(bed.checkpoint(), fail.clone()), Box::new(OsEntropy)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    fail.set(2);
    let (done, _) = rotate(&mut v, &s, BY_PASSWORD);
    assert!(!done.unwrap(), "must not claim to be finished");
    drop(v);
    let new_file = fs::read(&bed.db).unwrap();

    fs::write(&bed.db, &old_file).unwrap();
    let note = fs::read(&bed.note).unwrap();
    let (mut v, s) = bed.unlocked().unwrap();
    assert!(v.status(&s).unwrap() == Status::Interrupted);
    assert!(v.read(&s, item).unwrap().1.secret == "dummy");
    assert_eq!(err(v.put(&s, RequestId(id()), ItemId(id()), None, &login("x"))), VaultError::RotationInterrupted);
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    assert_eq!(err(v.confirm_recovery(&s, &new, &Key::from_code(&code).unwrap())), VaultError::RotationInterrupted);
    drop(v);
    assert!(fs::read(&bed.note).unwrap() == note, "nothing but the owner's choice may change the checkpoint");

    // Without interference the announced vault is accepted and the matter is closed.
    fs::write(&bed.db, &new_file).unwrap();
    let mut v = bed.load().unwrap();
    let s = v.unlock(Credential::Password(NEW_PASSWORD)).unwrap();
    assert!(v.status(&s).unwrap() != Status::Interrupted);
    drop(v);
    assert!(bed.checkpoint().load().unwrap().unwrap().next.is_none());
    fs::write(&bed.db, &old_file).unwrap();
    assert_eq!(err(bed.unlocked()), VaultError::IntegrityFailure);

    // Or the owner repeats it from the old vault, which retires the first attempt.
    fs::write(&bed.note, &note).unwrap();
    let (mut v, s) = bed.unlocked().unwrap();
    assert!(rotate(&mut v, &s, BY_PASSWORD).0.unwrap());
    drop(v);
    fs::write(&bed.db, &new_file).unwrap();
    assert!(bed.load().unwrap().unlock(Credential::Password(NEW_PASSWORD)).is_err());
}

#[test]
fn a_restored_vault_remembers_its_origin_after_replacing_the_keys() {
    let bed = Bed::new();
    bed.add("dummy");
    let (v, s) = bed.unlocked().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let (file, db, note) = (dir.path().join("b"), dir.path().join("vault.db"), dir.path().join("checkpoint"));
    v.backup(&s, &file, BY_PASSWORD).unwrap();
    restore(&file, BY_PASSWORD, None, &db, &mut FileCheckpoint::new(note.clone()), PASSWORD, &OsEntropy).unwrap();
    let mut v = Vault::load(&db, FileCheckpoint::new(note), Box::new(OsEntropy)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let origin = v.origin(&s).unwrap();
    assert!(origin.is_some() && rotate(&mut v, &s, BY_PASSWORD).0.unwrap());
    let s = v.unlock(Credential::Password(NEW_PASSWORD)).unwrap();
    assert!(v.origin(&s).unwrap() == origin);
}

/// Files that hold anything. SQLite's emptied journal and the lock file do not.
fn files(bed: &Bed) -> Vec<String> {
    files_in(bed.db.parent().unwrap())
}

fn files_in(dir: &std::path::Path) -> Vec<String> {
    let mut names: Vec<_> = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap())
        .filter(|e| e.metadata().unwrap().len() > 0)
        .map(|e| e.file_name().into_string().unwrap())
        .collect();
    names.sort();
    names
}

fn whole_folder(bed: &Bed) -> Vec<u8> {
    files(bed).iter().flat_map(|f| fs::read(bed.db.with_file_name(f)).unwrap()).collect()
}

/// A process that dies right after a commit can leave a finished journal, full of deleted data,
/// that SQLite itself never cleans up while the vault is only read.
#[test]
fn a_leftover_journal_does_not_survive_replacing_the_keys() {
    let bed = Bed::new();
    bed.add("dummy");
    let old = stored(&bed.db);
    let mut journal = vec![0u8; 512];
    old.iter().for_each(|o| journal.extend(o));
    fs::write(bed.db.with_file_name("vault.db-journal"), &journal).unwrap();
    let (mut v, s) = bed.unlocked().unwrap();
    assert!(rotate(&mut v, &s, BY_PASSWORD).0.unwrap());
    drop(v);
    assert_eq!(leftovers(&whole_folder(&bed), &old), 0);
    bed.load().unwrap().unlock(Credential::Password(NEW_PASSWORD)).unwrap();
}

#[test]
fn a_replacement_that_cannot_be_confirmed_says_so_every_time() {
    let bed = Bed::new();
    bed.add("dummy");
    let broken = Rc::new(Cell::new(0));
    let open = || Vault::load(&bed.db, FailsAt(bed.checkpoint(), broken.clone()), Box::new(OsEntropy)).unwrap();
    let mut v = open();
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert_eq!(v.status(&s).unwrap(), Status::Normal);
    broken.set(2);
    assert!(!rotate(&mut v, &s, BY_PASSWORD).0.unwrap());
    drop(v);
    for want in [Status::Unconfirmed, Status::Replaced, Status::Normal] {
        broken.set(u32::from(want == Status::Unconfirmed));
        let mut v = open();
        let s = v.unlock(Credential::Password(NEW_PASSWORD)).unwrap();
        assert_eq!(v.status(&s).unwrap(), want);
    }
}

/// The lock belongs to the name, not to a file that a replacement could swap out.
#[test]
fn nobody_opens_the_vault_while_its_name_is_locked() {
    let bed = Bed::new();
    let lock = fs::OpenOptions::new().write(true).open(bed.db.with_file_name("vault.db-lock")).unwrap();
    lock.lock().unwrap();
    assert_eq!(err(bed.load()), VaultError::Busy);
    drop(lock);
    bed.unlocked().unwrap();
}

#[test]
fn creating_the_same_vault_twice_at_once_leaves_one_that_opens() {
    for round in 0..3u64 {
        let dir = tempfile::tempdir().unwrap();
        let (db, note) = (dir.path().join("vault.db"), dir.path().join("checkpoint"));
        let password = |i: u8| [b"dummy ".as_slice(), &[b'0' + i]].concat();
        let made: Vec<_> = std::thread::scope(|t| {
            let all: Vec<_> = (0..4u8)
                .map(|i| {
                    let (db, note) = (&db, &note);
                    t.spawn(move || {
                        std::thread::sleep(std::time::Duration::from_millis(u64::from(i) * round * 40));
                        create(db, &mut FileCheckpoint::new(note.clone()), &password(i), &OsEntropy)
                    })
                })
                .collect();
            all.into_iter().map(|h| h.join().unwrap()).collect()
        });
        let winners: Vec<_> = (0..4u8).filter(|i| made[usize::from(*i)].is_ok()).collect();
        assert_eq!(winners.len(), 1, "{made:?}");
        let mut v = Vault::load(&db, FileCheckpoint::new(note), Box::new(OsEntropy)).unwrap();
        let s = v.unlock(Credential::Password(&password(winners[0]))).unwrap();
        assert_eq!(v.status(&s).unwrap(), Status::Normal);
    }
}

/// Where there are no hard links, a vault's name is first claimed with an empty file.
#[test]
fn a_creation_that_stopped_after_claiming_the_name_can_be_repeated() {
    let bed = Bed::new();
    let note = bed.checkpoint().load().unwrap().unwrap();
    fs::write(&bed.db, b"").unwrap();
    let again = || create(&bed.db, &mut bed.checkpoint(), b"dummy", &OsEntropy);
    // An established vault that became empty is damage, not an unfinished creation.
    assert_eq!(again(), Err(VaultError::AlreadyExists));
    bed.checkpoint().save(&Checkpoint { established: false, ..note }).unwrap();
    again().unwrap();
    bed.load().unwrap().unlock(Credential::Password(b"dummy")).unwrap();
}

/// The disk under a backup says that it wrote something, and keeps something else.
#[test]
fn a_backup_that_does_not_read_back_is_not_kept_and_the_disk_is_blamed() {
    let bed = Bed::new();
    bed.add("dummy");
    let long = "x".repeat(100_000); // more than is read at a time
    bed.add(&long);
    let (v, s) = bed.unlocked().unwrap();
    let file = bed.db.with_file_name("backup");
    let partial = bed.db.with_file_name("backup.vlt-partial");
    for damage in [false, true] {
        let mut steps = 0;
        let made = write_aside(&file, &mut |step| {
            steps += 1;
            // One for the start and one for each item, then the same again to read it back.
            if damage && steps == 4 {
                let mut bytes = fs::read(&partial).unwrap();
                *bytes.last_mut().unwrap() ^= 1;
                fs::write(&partial, bytes).unwrap();
            }
            step(&v, &s)
        });
        assert_eq!(made, if damage { Err(VaultError::Storage) } else { Ok(2) });
        assert_eq!((file.exists(), partial.exists()), (!damage, false));
        let _ = fs::remove_file(&file);
    }
}

/// The note was made by a version that is used in earnest. Whatever the file says, nobody may be told that
/// the vault only ever held dummies.
#[test]
fn a_vault_with_a_note_is_never_taken_for_a_trial() {
    let bed = Bed::new();
    let was = stored_bootstrap(&bed.db, None);
    assert_eq!(was[1..3], [0, 1]);
    let mut other = was.clone();
    other[2] = 0;
    stored_bootstrap(&bed.db, Some(&other));
    for password in [PASSWORD, b"wrong"] {
        assert_eq!(err(bed.load().unwrap().unlock(Credential::Password(password))), VaultError::IntegrityFailure);
    }
    stored_bootstrap(&bed.db, Some(&was));
    // The list of items, under a digest that fits.
    bed.sql(|c| {
        let mut list: Vec<u8> = c.query_row("SELECT envelope FROM objects WHERE digest = (SELECT head FROM vault)", [], |r| r.get(0)).unwrap();
        list[2] = 0;
        let head = vault_format::digest(vault_format::ObjectKind::Manifest, &list).0;
        c.execute("INSERT INTO objects VALUES (?1, ?2)", params![head, list]).unwrap();
        c.execute("UPDATE vault SET head = ?1", [head]).unwrap();
    });
    assert_eq!(err(bed.load().unwrap().unlock(BY_PASSWORD)), VaultError::IntegrityFailure);
}
