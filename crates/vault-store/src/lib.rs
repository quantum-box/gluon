//! Storage for sealed envelopes. This crate has no access to keys or plaintext types.

use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension, config::DbConfig, params};
use std::fs::{self, File, OpenOptions};
use std::io::ErrorKind;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use vault_types::*;

/// 2: every file was written with secure_delete, so none holds leftovers of deleted envelopes.
const SQL_SCHEMA: i64 = 2;
const VAULT: &str = "CREATE TABLE vault (id INTEGER PRIMARY KEY CHECK (id = 1), bootstrap BLOB NOT NULL, head BLOB NOT NULL) STRICT";
const OBJECTS: &str = "CREATE TABLE objects (digest BLOB PRIMARY KEY, envelope BLOB NOT NULL) STRICT, WITHOUT ROWID";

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
fn lock(path: &Path) -> Result<File> {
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

fn io(_: std::io::Error) -> VaultError {
    VaultError::Storage
}

/// Publishes a finished file under its final name. Never replaces an existing file.
pub fn place(staged: &Path, path: &Path) -> Result<()> {
    let taken = |e: std::io::Error| match e.kind() {
        ErrorKind::AlreadyExists => VaultError::AlreadyExists,
        _ => VaultError::Storage,
    };
    match fs::hard_link(staged, path) {
        Ok(()) => fs::remove_file(staged).map_err(io)?,
        Err(e) if e.kind() == ErrorKind::AlreadyExists => return Err(VaultError::AlreadyExists),
        // Some external drives have no hard links: claim the name first, then replace our own claim.
        Err(_) => {
            OpenOptions::new().write(true).create_new(true).mode(0o600).open(path).map_err(taken)?;
            fs::rename(staged, path).map_err(io)?;
        }
    }
    sync_directory(path)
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
        let lock = lock(path)?;
        Self::build(path, Some(lock))
    }

    fn build(path: &Path, lock: Option<File>) -> Result<Self> {
        let staged = beside(path, "-staging");
        let _ = fs::remove_file(&staged); // ciphertext left by an interrupted attempt
        let _ = fs::remove_file(beside(&staged, "-journal"));
        OpenOptions::new().write(true).create_new(true).mode(0o600).open(&staged).map_err(io)?;
        let mut new = Self { db: None, staged, _lock: lock };
        let store = Store::connect(&new.staged, None)?;
        store.db.execute_batch(&format!("BEGIN;{VAULT};{OBJECTS};PRAGMA user_version={SQL_SCHEMA};")).map_err(storage)?;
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
        let lock = lock(path)?;
        Self::attach(path, Some(lock))
    }

    fn attach(path: &Path, lock: Option<File>) -> Result<Self> {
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
        c.execute_batch(
            "PRAGMA locking_mode=EXCLUSIVE; PRAGMA journal_mode=TRUNCATE; PRAGMA synchronous=EXTRA;
             PRAGMA fullfsync=ON; PRAGMA temp_store=MEMORY; PRAGMA cell_size_check=ON;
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
        let version: i64 = self.db.query_row("PRAGMA user_version", [], |r| r.get(0)).map_err(storage)?;
        if version != SQL_SCHEMA {
            return Err(VaultError::UnsupportedFormat);
        }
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

impl Storage for Store {
    fn bootstrap(&self) -> Result<Vec<u8>> {
        let (n, b) = self
            .db
            .query_row(
                "SELECT length(bootstrap), iif(length(bootstrap) <= ?1, bootstrap, x'') FROM vault WHERE id = 1",
                [limits::BOOTSTRAP as i64],
                |r| Ok((r.get::<_, i64>(0)?, r.get(1)?)),
            )
            .map_err(storage)?;
        if n > limits::BOOTSTRAP as i64 { Err(VaultError::ResourceLimit) } else { Ok(b) }
    }

    fn head(&self) -> Result<Digest> {
        let b: Vec<u8> = self.db.query_row("SELECT head FROM vault WHERE id = 1", [], |r| r.get(0)).map_err(storage)?;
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
        if let Some(b) = c.bootstrap {
            tx.execute("UPDATE vault SET bootstrap = ?1 WHERE id = 1", [b])?;
        }
        if tx.execute("UPDATE vault SET head = ?1 WHERE id = 1 AND head = ?2", params![c.head.0, c.base.0])? != 1 {
            return Err(rusqlite::Error::StatementChangedRows(0));
        }
        tx.commit()
    }
}
