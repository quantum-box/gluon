//! Notes in plain files, for tests and for Android. Never in the library for a Mac or an iPhone.
//!
//! Android has no keychain: whoever could put an old file back in the app's own folder could do the same with anything
//! else that the app keeps. So there these notes catch accidents, and no more is claimed.

use crate::{Checkpoint, CheckpointStore, MAX, Registry, place_folder};
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use vault_types::*;

/// Also how apple/check.sh finds this code in a program whose symbols were removed.
const STAGING: &str = "note-kept-in-a-file";

/// Development stand-in, with the same weakness as `FileCheckpoint`.
pub struct FileRegistry {
    root: PathBuf,
}

impl FileRegistry {
    pub fn new(root: PathBuf) -> Self {
        Self { root }
    }
}

impl Registry for FileRegistry {
    fn current(&self) -> Result<Option<PlaceId>> {
        let mut text = Vec::new();
        match File::open(self.root.join("current")) {
            Ok(f) => f.take(64).read_to_end(&mut text).map_err(|_| VaultError::CheckpointUnavailable)?,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(VaultError::CheckpointUnavailable),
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
    let staging = path.with_extension(STAGING);
    (|| -> std::io::Result<()> {
        let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&staging)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        fs::rename(&staging, path)?;
        sync_name(path)
    })()
    .map_err(|_| VaultError::CheckpointUnavailable)
}

fn sync_name(path: &Path) -> std::io::Result<()> {
    File::open(path.parent().ok_or(ErrorKind::InvalidInput)?)?.sync_all()
}

/// Development stand-in. Someone who can replace the database can usually replace this file too,
/// so it catches accidents and partial restores, not a determined attacker. For tests and `vlt-dev` only.
pub struct FileCheckpoint {
    path: PathBuf,
}

impl FileCheckpoint {
    pub fn new(path: PathBuf) -> Self {
        Self { path }
    }
}

impl CheckpointStore for FileCheckpoint {
    fn load(&self) -> Result<Option<Checkpoint>> {
        let file = match File::open(&self.path) {
            Ok(f) => f,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err(VaultError::CheckpointUnavailable),
        };
        // A note left by a process that was killed may be visible but not yet safe from a power cut.
        // Building on it before it is would let the vault move on without it.
        sync_name(&self.path).map_err(|_| VaultError::CheckpointUnavailable)?;
        let mut bytes = Vec::new();
        file.take(MAX as u64 + 1).read_to_end(&mut bytes).map_err(|_| VaultError::CheckpointUnavailable)?;
        Checkpoint::decode(&bytes).map(Some)
    }

    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        write_whole(&self.path, &c.encode())
    }
}
