//! Storage for sealed envelopes. This crate has no access to keys or plaintext types.

use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension, config::DbConfig, params};
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use vault_types::format::STORE_SCHEMA;
use vault_types::*;

const VAULT: &str = "CREATE TABLE vault (id INTEGER PRIMARY KEY CHECK (id = 1), bootstrap BLOB NOT NULL, head BLOB NOT NULL) STRICT";
const OBJECTS: &str = "CREATE TABLE objects (digest BLOB PRIMARY KEY, envelope BLOB NOT NULL) STRICT, WITHOUT ROWID";

/// Writes every object anew, as part of the transaction that deletes some. `secure_delete` alone is not enough:
/// when SQLite rearranges a page, copies of what it moved stay in the free part of that page, and they are not
/// wiped when the object itself is deleted later. Emptying the table wipes its pages whole.
const REWRITE: &str = "CREATE TEMP TABLE kept AS SELECT * FROM objects; DELETE FROM objects;
    INSERT INTO objects SELECT * FROM kept ORDER BY digest; DROP TABLE kept;";

/// The rewrite holds every envelope in memory, and the file is untrusted: it may be full of objects that the
/// vault does not know. With more bytes than this, saving goes on without it, with `secure_delete` alone.
const REWRITE_LIMIT: i64 = 128 * 1024 * 1024;

fn storage(e: rusqlite::Error) -> VaultError {
    match e.sqlite_error_code() {
        Some(ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked) => VaultError::Busy,
        Some(ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt) => VaultError::IntegrityFailure,
        _ => VaultError::Storage,
    }
}

pub struct Object {
    pub digest: Digest,
    pub envelope: Vec<u8>,
}

/// One atomic step from `base` to `head`.
pub struct Change<'a> {
    pub base: Digest,
    pub head: Digest,
    pub add: &'a [Object],
    pub drop: &'a [Digest],
    pub bootstrap: Option<&'a [u8]>,
}

/// What the vault needs from storage. Everything it returns is untrusted.
pub trait Storage {
    fn bootstrap(&self) -> Result<Vec<u8>>;
    fn head(&self) -> Result<Digest>;
    fn contains(&self, d: &Digest) -> Result<bool>;
    /// Must refuse anything larger than `max` without loading it. The caller checks the digest.
    fn object(&self, d: &Digest, max: usize) -> Result<Vec<u8>>;
    /// All or nothing, and durable on success. `NotCommitted` only if certain nothing changed.
    fn commit(&mut self, change: &Change<'_>) -> Result<()>;
    /// Makes the state now visible survive a power cut. Required before a checkpoint may name it.
    fn settle(&self) -> Result<()>;
    type Stage: Stage;
    fn stage(&self) -> Result<Self::Stage>;
    /// Puts a finished stage in place of everything here, in one step, and makes that durable.
    /// `NotCommitted` only if certain nothing changed.
    fn replace(&mut self, stage: Self::Stage) -> Result<()>;
}

/// A new database being built beside the current one. Dropping it unplaced deletes it.
pub trait Stage {
    type Db: Storage;
    fn add(&mut self, o: &Object) -> Result<()>;
    /// Saves everything and reopens it from scratch, so the caller can check it before it is used.
    fn finish(&mut self, bootstrap: &[u8], head: &Digest) -> Result<Self::Db>;
}

/// One process at a time, readers included.
pub struct Store {
    db: Connection,
    path: PathBuf,
    /// None only for a stage, which is covered by the lock of the vault it is built for.
    lock: Option<File>,
}

fn beside(path: &Path, suffix: &str) -> PathBuf {
    let mut p = path.to_path_buf().into_os_string();
    p.push(suffix);
    p.into()
}

/// SQLite's own lock belongs to a file that may be replaced. This one belongs to the name,
/// so nobody can still be waiting on a file that is no longer the vault. Never deleted.
pub fn hold(path: &Path) -> Result<File> {
    let f = OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(beside(path, "-lock")).map_err(io)?;
    let start = Instant::now();
    loop {
        match f.try_lock() {
            Ok(()) => return Ok(f),
            Err(fs::TryLockError::WouldBlock) if start.elapsed() < Duration::from_secs(5) => {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(fs::TryLockError::WouldBlock) => return Err(VaultError::Busy),
            Err(fs::TryLockError::Error(_)) => return Err(VaultError::Storage),
        }
    }
}

/// For the one row every vault has.
fn the_row(e: rusqlite::Error) -> VaultError {
    if e == rusqlite::Error::QueryReturnedNoRows { VaultError::IntegrityFailure } else { storage(e) }
}

fn check_version(version: i64) -> Result<()> {
    match version {
        STORE_SCHEMA => Ok(()),
        1 | 2 => Err(VaultError::TrialFormat),
        _ if version > STORE_SCHEMA => Err(VaultError::UnsupportedFormat),
        _ => Err(VaultError::IntegrityFailure),
    }
}

/// Stops at a database of another version before SQLite touches it: SQLite would undo a write that was cut
/// short, and our settings would change how the file is written, both of which are for its own version to do.
/// Reads the header as SQLite documents it. Must run before our own SQLite holds the file (see `settle`).
fn check_header(path: &Path) -> Result<()> {
    let mut head = Vec::new();
    if !fs::symlink_metadata(path).map_err(io)?.is_file() {
        return Ok(()); // refused by SQLite, and opening a pipe would never end
    }
    File::open(path).map_err(io)?.take(100).read_to_end(&mut head).map_err(io)?;
    if head.len() < 100 || !head.starts_with(b"SQLite format 3\0") {
        return Ok(()); // damaged, which SQLite will find
    }
    check_version(i32::from_be_bytes([head[60], head[61], head[62], head[63]]).into())?;
    // 2 stands for a write-ahead log, which we never use. The number that counts may then be in that log.
    if head[18..20] == [2, 2] { Err(VaultError::UnsupportedFormat) } else { Ok(()) }
}

fn io(_: std::io::Error) -> VaultError {
    VaultError::Storage
}

/// Publishes a finished file under its final name. Never replaces an existing file.
pub fn place(staged: &Path, path: &Path) -> Result<()> {
    match fs::hard_link(staged, path) {
        Ok(()) => fs::remove_file(staged).map_err(io)?,
        Err(e) if e.kind() == ErrorKind::AlreadyExists => return Err(VaultError::AlreadyExists),
        Err(_) => place_by_claim(staged, path)?,
    }
    sync_directory(path)
}

/// Some external drives have no hard links: claim the name first, then replace our own claim.
/// Stopped in between, this leaves an empty file under the final name.
fn place_by_claim(staged: &Path, path: &Path) -> Result<()> {
    OpenOptions::new().write(true).create_new(true).mode(0o600).open(path).map_err(|e| match e.kind() {
        ErrorKind::AlreadyExists => VaultError::AlreadyExists,
        _ => VaultError::Storage,
    })?;
    fs::rename(staged, path).map_err(|_| {
        let _ = fs::remove_file(path);
        VaultError::Storage
    })
}

/// Ends the name of a file that is not finished.
pub const PARTIAL: &str = ".vlt-partial";

/// A temporary file next to `target`, held by one process at a time. The name is fixed, so an
/// abandoned one is found and replaced by the next attempt instead of staying behind unnoticed.
pub fn partial(target: &Path) -> Result<(File, PathBuf)> {
    let path = beside(target, PARTIAL);
    let own = |f: &File| -> Result<()> {
        f.try_lock().map_err(|_| VaultError::Busy)?;
        // Whoever held it before may have finished and moved on to another file.
        let m = f.metadata().map_err(io)?;
        if inode(&path).is_ok_and(|i| i == (m.dev(), m.ino())) { Ok(()) } else { Err(VaultError::Busy) }
    };
    if let Ok(old) = File::open(&path) {
        own(&old)?;
        // Not truncated: it may still share its contents with a finished backup.
        fs::remove_file(&path).map_err(io)?;
    }
    let new = OpenOptions::new().read(true).write(true).create_new(true).mode(0o600).open(&path).map_err(io)?;
    own(&new)?;
    Ok((new, path))
}

/// Creates a folder whose name, and those of any new parents, will survive a power cut.
pub fn create_folder(path: &Path) -> Result<()> {
    let new = path.ancestors().take_while(|p| !p.as_os_str().is_empty() && !p.exists()).count();
    fs::create_dir_all(path).map_err(io)?;
    let full = path.canonicalize().map_err(io)?;
    for (i, parent) in full.ancestors().skip(1).take(path.components().count()).enumerate() {
        let synced = File::open(parent).and_then(|d| d.sync_all());
        // The others may be left from an attempt that stopped early, or may not be ours to sync.
        if i < new {
            synced.map_err(io)?;
        }
    }
    Ok(())
}

fn sync_directory(path: &Path) -> Result<()> {
    File::open(directory(path)?).and_then(|f| f.sync_all()).map_err(io)
}

fn inode(path: &Path) -> Result<(u64, u64)> {
    fs::symlink_metadata(path).map(|m| (m.dev(), m.ino())).map_err(io)
}

pub fn directory(path: &Path) -> Result<&Path> {
    match path.parent() {
        Some(p) if p.as_os_str().is_empty() => Ok(Path::new(".")),
        Some(p) => Ok(p),
        None => Err(VaultError::Storage),
    }
}

/// A new database under a temporary name.
pub struct Staging {
    db: Option<Store>,
    staged: PathBuf,
    _lock: Option<File>,
}

impl Staging {
    /// For a vault that does not exist yet.
    pub fn begin(path: &Path) -> Result<Self> {
        let lock = hold(path)?;
        Self::build(path, Some(lock))
    }

    fn build(path: &Path, lock: Option<File>) -> Result<Self> {
        let staged = beside(path, "-staging");
        let _ = fs::remove_file(&staged); // ciphertext left by an interrupted attempt
        let _ = fs::remove_file(beside(&staged, "-journal"));
        OpenOptions::new().write(true).create_new(true).mode(0o600).open(&staged).map_err(io)?;
        let mut new = Self { db: None, staged, _lock: lock };
        let store = Store::connect(&new.staged, None)?;
        store.db.execute_batch(&format!("BEGIN;{VAULT};{OBJECTS};PRAGMA user_version={STORE_SCHEMA};")).map_err(storage)?;
        new.db = Some(store);
        Ok(new)
    }

    fn db(&self) -> Result<&Connection> {
        self.db.as_ref().map(|s| &s.db).ok_or(VaultError::Storage)
    }

    pub fn place(&self, path: &Path) -> Result<()> {
        place(&self.staged, path)
    }
}

impl Stage for Staging {
    type Db = Store;

    fn add(&mut self, o: &Object) -> Result<()> {
        self.db()?.execute("INSERT INTO objects VALUES (?1, ?2)", params![o.digest.0, o.envelope]).map_err(storage)?;
        Ok(())
    }

    fn finish(&mut self, bootstrap: &[u8], head: &Digest) -> Result<Store> {
        let db = self.db()?;
        db.execute("INSERT INTO vault VALUES (1, ?1, ?2)", params![bootstrap, head.0]).map_err(storage)?;
        db.execute_batch("COMMIT").map_err(storage)?;
        self.db = None;
        File::open(&self.staged).and_then(|f| f.sync_all()).map_err(io)?;
        Store::attach(&self.staged, None)
    }
}

impl Drop for Staging {
    fn drop(&mut self) {
        self.db = None;
        let _ = fs::remove_file(&self.staged);
        let _ = fs::remove_file(beside(&self.staged, "-journal"));
    }
}

impl Store {
    pub fn open(path: &Path) -> Result<Self> {
        if !path.try_exists().map_err(|_| VaultError::Storage)? {
            return Err(VaultError::NotFound);
        }
        let lock = hold(path)?;
        Self::attach(path, Some(lock))
    }

    fn attach(path: &Path, lock: Option<File>) -> Result<Self> {
        check_header(path)?;
        let store = Self::connect(path, lock)?;
        store.check_schema()?;
        Ok(store)
    }

    fn connect(path: &Path, lock: Option<File>) -> Result<Self> {
        let flags = OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_NOFOLLOW;
        // NOFOLLOW rejects a symlink anywhere in the path, so resolve the directory first.
        let dir = directory(path)?.canonicalize().map_err(|_| VaultError::Storage)?;
        let path = dir.join(path.file_name().ok_or(VaultError::Storage)?);
        let found = inode(&path)?;
        let c = Connection::open_with_flags(&path, flags).map_err(storage)?;
        for (option, on) in [
            (DbConfig::SQLITE_DBCONFIG_DEFENSIVE, true),
            (DbConfig::SQLITE_DBCONFIG_TRUSTED_SCHEMA, false),
            (DbConfig::SQLITE_DBCONFIG_ENABLE_TRIGGER, false),
            (DbConfig::SQLITE_DBCONFIG_ENABLE_VIEW, false),
        ] {
            if c.set_db_config(option, on).map_err(storage)? != on {
                return Err(VaultError::Storage);
            }
        }
        // fullfsync comes first: the others read the file, which is when SQLite undoes a write cut
        // short by a power cut. Without it, a second cut could lose that repair but not the journal's end.
        c.execute_batch(
            "PRAGMA fullfsync=ON; PRAGMA locking_mode=EXCLUSIVE; PRAGMA journal_mode=TRUNCATE;
             PRAGMA synchronous=EXTRA; PRAGMA temp_store=MEMORY; PRAGMA cell_size_check=ON;
             PRAGMA secure_delete=ON;",
        )
        .map_err(storage)?;
        // Settings can be refused silently, so read back the ones durability depends on.
        let journal: String = c.query_row("PRAGMA journal_mode", [], |r| r.get(0)).map_err(storage)?;
        let sync: i64 = c.query_row("PRAGMA synchronous", [], |r| r.get(0)).map_err(storage)?;
        let full: i64 = c.query_row("PRAGMA fullfsync", [], |r| r.get(0)).map_err(storage)?;
        let wipe: i64 = c.query_row("PRAGMA secure_delete", [], |r| r.get(0)).map_err(storage)?;
        if (journal.as_str(), sync, full, wipe) != ("truncate", 3, 1, 1) {
            return Err(VaultError::Storage);
        }
        // Exclusive locking mode keeps this lock after the empty transaction ends.
        c.execute_batch("BEGIN EXCLUSIVE; COMMIT;").map_err(storage)?;
        // A second check that this is still the vault, in case something ignored the lock file.
        if inode(&path)? != found {
            return Err(VaultError::Busy);
        }
        Ok(Self { db: c, path, lock })
    }

    /// The file is untrusted: accept exactly our two tables and nothing else.
    fn check_schema(&self) -> Result<()> {
        check_version(self.db.query_row("PRAGMA user_version", [], |r| r.get(0)).map_err(storage)?)?;
        let mut q = self.db.prepare("SELECT sql FROM sqlite_schema ORDER BY name LIMIT 3").map_err(storage)?;
        let found: Vec<Option<String>> =
            q.query_map([], |r| r.get(0)).and_then(Iterator::collect).map_err(storage)?;
        if found.iter().map(Option::as_deref).eq([Some(OBJECTS), Some(VAULT)]) {
            Ok(())
        } else {
            Err(VaultError::IntegrityFailure)
        }
    }

}

/// A private copy of a database that was refused. The original is only read: opening it could
/// already change it, because SQLite first undoes a write that was cut short.
pub struct Salvage {
    db: Option<Store>,
    copy: PathBuf,
    /// Nobody may open the original meanwhile.
    _lock: File,
}

impl Salvage {
    /// `scratch` is where the copy goes: a name of its own, in a folder private to the user.
    pub fn of(path: &Path, scratch: &Path) -> Result<Self> {
        if !path.try_exists().map_err(io)? {
            return Err(VaultError::NotFound);
        }
        let mut new = Self { db: None, copy: scratch.into(), _lock: hold(path)? };
        new.clear();
        copy(path, scratch)?;
        match copy(&beside(path, "-journal"), &beside(scratch, "-journal")) {
            Ok(()) | Err(VaultError::NotFound) => {}
            Err(e) => return Err(e),
        }
        new.db = Some(Store::attach(scratch, None)?);
        Ok(new)
    }

    pub fn store(&self) -> Result<&Store> {
        self.db.as_ref().ok_or(VaultError::Storage)
    }

    fn clear(&mut self) {
        self.db = None;
        let _ = fs::remove_file(&self.copy);
        let _ = fs::remove_file(beside(&self.copy, "-journal"));
    }
}

impl Drop for Salvage {
    fn drop(&mut self) {
        self.clear();
    }
}

fn copy(from: &Path, to: &Path) -> Result<()> {
    let meta = match fs::symlink_metadata(from) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Err(VaultError::NotFound),
        other => other.map_err(io)?,
    };
    if !meta.is_file() {
        return Err(VaultError::IntegrityFailure);
    }
    let mut out = OpenOptions::new().write(true).create_new(true).mode(0o600).open(to).map_err(io)?;
    let mut file = File::open(from).map_err(io)?.take(limits::BACKUP + 1);
    if std::io::copy(&mut file, &mut out).map_err(io)? > limits::BACKUP {
        return Err(VaultError::ResourceLimit);
    }
    Ok(())
}

impl Storage for Store {
    fn bootstrap(&self) -> Result<Vec<u8>> {
        let (n, b) = self
            .db
            .query_row(
                "SELECT length(bootstrap), iif(length(bootstrap) <= ?1, bootstrap, x'') FROM vault WHERE id = 1",
                [limits::BOOTSTRAP as i64],
                |r| Ok((r.get::<_, i64>(0)?, r.get(1)?)),
            )
            .map_err(the_row)?;
        if n > limits::BOOTSTRAP as i64 { Err(VaultError::ResourceLimit) } else { Ok(b) }
    }

    fn head(&self) -> Result<Digest> {
        let b: Vec<u8> = self.db.query_row("SELECT head FROM vault WHERE id = 1", [], |r| r.get(0)).map_err(the_row)?;
        b.try_into().map(Digest).map_err(|_| VaultError::IntegrityFailure)
    }

    fn contains(&self, d: &Digest) -> Result<bool> {
        self.db.query_row("SELECT EXISTS (SELECT 1 FROM objects WHERE digest = ?1)", [d.0], |r| r.get(0)).map_err(storage)
    }

    fn object(&self, d: &Digest, max: usize) -> Result<Vec<u8>> {
        let size: Option<i64> = self
            .db
            .query_row("SELECT length(envelope) FROM objects WHERE digest = ?1", [d.0], |r| r.get(0))
            .optional()
            .map_err(storage)?;
        match size {
            None => Err(VaultError::IntegrityFailure),
            Some(n) if n > max as i64 => Err(VaultError::ResourceLimit),
            Some(_) => self
                .db
                .query_row("SELECT envelope FROM objects WHERE digest = ?1", [d.0], |r| r.get(0))
                .map_err(storage),
        }
    }

    fn commit(&mut self, change: &Change<'_>) -> Result<()> {
        if self.try_commit(change).is_ok() {
            return Ok(());
        }
        // An error during COMMIT does not say whether it took effect, and a new state that is
        // visible may still not be durable. Only an unchanged one is a clear answer.
        match self.head() {
            Ok(now) if now == change.base && self.db.is_autocommit() => Err(VaultError::NotCommitted),
            _ => Err(VaultError::Indeterminate),
        }
    }

    /// SQLite ends a commit by emptying the journal. If that were lost in a power cut, the journal
    /// would undo the commit; and until it is empty it holds what the commit deleted.
    /// The database file itself was synced before that point, and must not be opened here:
    /// closing any handle to it would drop SQLite's lock.
    fn settle(&self) -> Result<()> {
        if !self.db.is_autocommit() {
            return Err(VaultError::Storage); // the journal is still needed
        }
        match OpenOptions::new().write(true).open(beside(&self.path, "-journal")) {
            Ok(f) => f.set_len(0).and_then(|()| f.sync_all()).map_err(io)?,
            Err(e) if e.kind() == ErrorKind::NotFound => {}
            Err(_) => return Err(VaultError::Storage),
        }
        sync_directory(&self.path)
    }

    type Stage = Staging;

    fn stage(&self) -> Result<Staging> {
        Staging::build(&self.path, None)
    }

    fn replace(&mut self, stage: Staging) -> Result<()> {
        // The old journal keeps its name, so it must be empty for good before a new file sits beside it.
        self.settle().map_err(|_| VaultError::NotCommitted)?;
        if stage.db.is_some() || fs::rename(&stage.staged, &self.path).is_err() {
            return Err(if stage.staged.exists() { VaultError::NotCommitted } else { VaultError::Indeterminate });
        }
        // Close the old file before opening the new one: they share a journal name.
        let reopened = Connection::open_in_memory().map_err(storage).and_then(|none| {
            self.db = none;
            sync_directory(&self.path)?;
            Self::attach(&self.path, self.lock.take())
        });
        *self = reopened.map_err(|_| VaultError::Indeterminate)?;
        self.settle().map_err(|_| VaultError::Indeterminate)
    }
}

impl Store {
    fn try_commit(&mut self, c: &Change<'_>) -> rusqlite::Result<()> {
        let tx = self.db.transaction()?;
        for o in c.add {
            tx.execute("INSERT INTO objects VALUES (?1, ?2)", params![o.digest.0, o.envelope])?;
        }
        for d in c.drop {
            tx.execute("DELETE FROM objects WHERE digest = ?1", [d.0])?;
        }
        // Asking for a length does not load the envelope.
        let small = || tx.query_row("SELECT total(length(envelope)) <= ?1 FROM objects", [REWRITE_LIMIT], |r| r.get(0));
        if !c.drop.is_empty() && small()? {
            tx.execute_batch(REWRITE)?;
        }
        if let Some(b) = c.bootstrap {
            tx.execute("UPDATE vault SET bootstrap = ?1 WHERE id = 1", [b])?;
        }
        if tx.execute("UPDATE vault SET head = ?1 WHERE id = 1 AND head = ?2", params![c.head.0, c.base.0])? != 1 {
            return Err(rusqlite::Error::StatementChangedRows(0));
        }
        tx.commit()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::io::Write;

    #[test]
    fn a_partial_file_has_one_owner_and_an_abandoned_one_is_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("backup");
        let (first, path) = partial(&target).unwrap();
        assert_eq!(partial(&target).err(), Some(VaultError::Busy));
        // Abandoned, and still sharing its contents with a finished file.
        (&first).write_all(b"finished").unwrap();
        fs::hard_link(&path, &target).unwrap();
        drop(first);
        let (second, _) = partial(&target).unwrap();
        assert_eq!(second.metadata().unwrap().len(), 0);
        assert_eq!(fs::read(&target).unwrap(), b"finished");
    }

    fn new_store(path: &Path) {
        let mut new = Staging::begin(path).unwrap();
        new.finish(b"bootstrap", &Digest([1; 32])).unwrap();
        new.place(path).unwrap();
    }

    /// Any bytes will do, as long as they do not repeat. The same ones each time, so that a failure repeats too.
    fn bytes(state: &mut u64, len: usize) -> Vec<u8> {
        let mut next = || {
            *state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
            let x = (*state ^ (*state >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
            let x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
            (x ^ (x >> 31)) as u8
        };
        (0..len).map(|_| next()).collect()
    }

    /// Without the rewrite, more than a third of such runs leave something behind.
    #[test]
    fn nothing_of_a_deleted_object_stays_in_the_file() {
        let mut state = 0;
        for run in 0..20 {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("vault.db");
            new_store(&path);
            let mut store = Store::open(&path).unwrap();
            let (mut live, mut gone) = (Vec::<Object>::new(), HashSet::new());
            for step in 1..60 {
                let len = 300 + usize::from(bytes(&mut state, 1)[0]) * 6;
                let digest = Digest(bytes(&mut state, 32).try_into().unwrap());
                let add = [Object { digest, envelope: bytes(&mut state, len) }];
                let old = (step > 20).then(|| live.swap_remove(usize::from(bytes(&mut state, 1)[0]) % live.len()));
                let drop: Vec<_> = old.iter().map(|o| o.digest).collect();
                let (base, head) = (Digest([step; 32]), Digest([step + 1; 32]));
                store.commit(&Change { base, head, add: &add, drop: &drop, bootstrap: None }).unwrap();
                live.extend(add);
                gone.extend(old.iter().flat_map(|o| o.envelope.as_chunks::<24>().0).copied());
                let file = fs::read(&path).unwrap();
                assert!(!file.array_windows::<24>().any(|w| gone.contains(w)), "run {run}, step {step}");
            }
            let count: usize = store.db.query_row("SELECT count(*) FROM objects", [], |r| r.get(0)).unwrap();
            assert_eq!(count, live.len());
            assert!(live.iter().all(|o| store.object(&o.digest, o.envelope.len()).unwrap() == o.envelope));
        }
    }

    #[test]
    fn a_file_too_large_to_rewrite_can_still_be_saved_to() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("vault.db");
        new_store(&path);
        let mut store = Store::open(&path).unwrap();
        let small = |n| Object { digest: Digest([n; 32]), envelope: vec![n; 500] };
        let head = |n| Digest([n; 32]);
        // How many rows a save touched shows whether it wrote the others anew.
        let mut save = |n: u8, add: &[Object], drop: &[Digest]| {
            let before = store.db.total_changes();
            store.commit(&Change { base: head(n), head: head(n + 1), add, drop, bootstrap: None }).unwrap();
            store.db.total_changes() - before
        };
        save(1, &[small(10), small(11), small(12)], &[]);
        assert!(save(2, &[], &[Digest([10; 32])]) > 2);
        let huge = Object { digest: Digest([99; 32]), envelope: vec![0; REWRITE_LIMIT as usize] };
        save(3, &[huge], &[]);
        assert_eq!(save(4, &[], &[Digest([11; 32])]), 2);
        assert!(!store.contains(&Digest([11; 32])).unwrap() && store.contains(&Digest([12; 32])).unwrap());
    }

    /// The programs in use now are the ones that will meet a database which a later version keeps differently.
    #[test]
    fn a_database_of_a_later_version_is_not_changed_in_any_way() {
        let dir = tempfile::tempdir().unwrap();
        let (path, copy) = (dir.path().join("vault.db"), dir.path().join("copy.db"));
        let refused = |path: &Path, why| {
            let before = fs::read(path).unwrap();
            assert_eq!(Store::open(path).err(), Some(why));
            assert!(fs::read(path).unwrap() == before);
        };
        new_store(&path);
        Store::open(&path).unwrap();
        let c = Connection::open(&path).unwrap();
        c.execute_batch("PRAGMA journal_mode=WAL; PRAGMA user_version=4; CREATE TABLE more (x);").unwrap();
        // While its log still holds the number: the file alone says that it is one of ours.
        for end in ["", "-wal"] {
            fs::copy(beside(&path, end), beside(&copy, end)).unwrap();
        }
        assert_eq!(fs::read(&copy).unwrap()[60..64], [0, 0, 0, 3]);
        let log = fs::read(beside(&copy, "-wal")).unwrap();
        refused(&copy, VaultError::UnsupportedFormat);
        assert!(fs::read(beside(&copy, "-wal")).unwrap() == log);
        drop(c);
        refused(&path, VaultError::UnsupportedFormat);
        assert!(!beside(&path, "-wal").exists() && !beside(&path, "-shm").exists());
        Connection::open(&path).unwrap().execute_batch("PRAGMA user_version=2").unwrap();
        refused(&path, VaultError::TrialFormat);
    }

    #[test]
    fn without_hard_links_a_failed_move_gives_the_name_back() {
        let dir = tempfile::tempdir().unwrap();
        let (from, to) = (dir.path().join("a"), dir.path().join("b"));
        assert_eq!(place_by_claim(&from, &to), Err(VaultError::Storage));
        assert!(!to.exists());
        fs::write(&from, "new").unwrap();
        place_by_claim(&from, &to).unwrap();
        fs::write(&from, "other").unwrap();
        assert_eq!(place_by_claim(&from, &to), Err(VaultError::AlreadyExists));
        assert_eq!(fs::read(&to).unwrap(), b"new");
    }

    #[test]
    fn folders_are_created_with_their_parents() {
        let dir = tempfile::tempdir().unwrap();
        let deep = dir.path().join("a/b/c");
        create_folder(&deep).unwrap();
        create_folder(&deep).unwrap();
        assert!(deep.is_dir());
    }
}
