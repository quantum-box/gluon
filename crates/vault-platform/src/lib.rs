//! The trust checkpoint: a note, kept outside the database, of the last state this device accepted.

use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use vault_format::cbor::{Reader, Writer};
use vault_types::*;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Checkpoint {
    pub identity: VaultIdentity,
    pub head: Digest,
    /// False only between "about to place the first database" and "database is in place".
    pub established: bool,
    /// The one vault allowed to replace this one, while its keys are being replaced.
    pub next: Option<Successor>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Successor {
    pub identity: VaultIdentity,
    pub head: Digest,
}

pub trait CheckpointStore {
    /// What it returns must be durable, even if a killed process left it.
    fn load(&self) -> Result<Option<Checkpoint>>;
    /// Must be durable when it returns.
    fn save(&mut self, checkpoint: &Checkpoint) -> Result<()>;
}

/// Knows which of the stored vaults is the one in use, and keeps a checkpoint for each.
/// A new vault is finished in a place of its own first; naming it here is what puts it in use.
pub trait Registry: Send {
    /// None only if certain that none was ever named.
    fn current(&self) -> Result<Option<PlaceId>>;
    /// In one step, and durable when it returns.
    fn set_current(&mut self, place: PlaceId) -> Result<()>;
    fn checkpoint(&self, place: PlaceId) -> Box<dyn CheckpointStore + Send>;
}

/// Development stand-in, with the same weakness as `FileCheckpoint`.
pub struct FileRegistry {
    root: PathBuf,
}

impl FileRegistry {
    pub fn new(root: PathBuf) -> Self {
        Self { root }
    }
}

pub fn place_folder(root: &Path, place: PlaceId) -> PathBuf {
    root.join("vaults").join(place.to_string())
}

impl Registry for FileRegistry {
    fn current(&self) -> Result<Option<PlaceId>> {
        let mut text = Vec::new();
        match File::open(self.root.join("current")) {
            Ok(f) => f.take(64).read_to_end(&mut text).map_err(|_| VaultError::Storage)?,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(VaultError::Storage),
        };
        std::str::from_utf8(&text).ok().and_then(PlaceId::from_name).map(Some).ok_or(VaultError::IntegrityFailure)
    }

    fn set_current(&mut self, place: PlaceId) -> Result<()> {
        write_whole(&self.root.join("current"), place.to_string().as_bytes())
    }

    fn checkpoint(&self, place: PlaceId) -> Box<dyn CheckpointStore + Send> {
        Box::new(FileCheckpoint::new(place_folder(&self.root, place).join("checkpoint")))
    }
}

/// Replaces a small file in one step.
fn write_whole(path: &Path, bytes: &[u8]) -> Result<()> {
    let staging = path.with_extension("new");
    (|| -> std::io::Result<()> {
        let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&staging)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        fs::rename(&staging, path)?;
        sync_name(path)
    })()
    .map_err(|_| VaultError::Storage)
}

fn sync_name(path: &Path) -> std::io::Result<()> {
    File::open(path.parent().ok_or(ErrorKind::InvalidInput)?)?.sync_all()
}

impl<C: CheckpointStore + ?Sized> CheckpointStore for Box<C> {
    fn load(&self) -> Result<Option<Checkpoint>> {
        (**self).load()
    }
    fn save(&mut self, checkpoint: &Checkpoint) -> Result<()> {
        (**self).save(checkpoint)
    }
}

/// Development stand-in. Someone who can replace the database can usually replace this file too,
/// so it catches accidents and partial restores, not a determined attacker. The macOS Keychain
/// must replace it before real secrets are stored.
pub struct FileCheckpoint {
    path: PathBuf,
}

impl FileCheckpoint {
    pub fn new(path: PathBuf) -> Self {
        Self { path }
    }
}

const MAX: usize = 256;

impl CheckpointStore for FileCheckpoint {
    fn load(&self) -> Result<Option<Checkpoint>> {
        let file = match File::open(&self.path) {
            Ok(f) => f,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(VaultError::Storage),
        };
        // A note left by a process that was killed may be visible but not yet safe from a power cut.
        // Building on it before it is would let the vault move on without it.
        sync_name(&self.path).map_err(|_| VaultError::Storage)?;
        let mut bytes = Vec::new();
        file.take(MAX as u64 + 1).read_to_end(&mut bytes).map_err(|_| VaultError::Storage)?;
        let mut r = Reader::new(&bytes, MAX)?;
        r.map(6)?;
        if r.f(0)?.u64()? != FORMAT_VERSION {
            return Err(VaultError::UnsupportedFormat);
        }
        let owner = OwnerId(r.f(1)?.fixed()?);
        let vault = VaultId(r.f(2)?.fixed()?);
        let head = Digest(r.f(3)?.fixed()?);
        let established = match r.f(4)?.u64()? {
            0 => false,
            1 => true,
            _ => return Err(VaultError::IntegrityFailure),
        };
        let next = match r.f(5)?.array(1)? {
            0 => None,
            _ if !established => return Err(VaultError::IntegrityFailure),
            _ => {
                r.map(3)?;
                let identity = VaultIdentity { owner: OwnerId(r.f(0)?.fixed()?), vault: VaultId(r.f(1)?.fixed()?) };
                Some(Successor { identity, head: Digest(r.f(2)?.fixed()?) })
            }
        };
        r.end()?;
        Ok(Some(Checkpoint { identity: VaultIdentity { owner, vault }, head, established, next }))
    }

    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        let mut w = Writer::default();
        w.map(6).f(0).u64(FORMAT_VERSION).f(1).bytes(&c.identity.owner.0).f(2).bytes(&c.identity.vault.0);
        w.f(3).bytes(&c.head.0).f(4).u64(c.established.into());
        w.f(5).array(c.next.iter().len());
        if let Some(n) = &c.next {
            w.map(3).f(0).bytes(&n.identity.owner.0).f(1).bytes(&n.identity.vault.0).f(2).bytes(&n.head.0);
        }
        write_whole(&self.path, &w.finish())
    }
}
