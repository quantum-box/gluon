//! The trust checkpoint: a note, kept outside the database, of the last state this device accepted.

#[cfg(feature = "file-notes")]
mod files;
#[cfg(target_os = "macos")]
mod keychain;

#[cfg(feature = "file-notes")]
pub use files::{FileCheckpoint, FileRegistry};
#[cfg(target_os = "macos")]
pub use keychain::{Keychain, KeychainRegistry, SystemKeychain};

use std::path::{Path, PathBuf};
use vault_format::cbor::{Reader, Writer};
use vault_types::format::{FORMAT_VERSION, check_version};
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

/// The largest encoded note, also of every later version.
const MAX: usize = 256;

impl Checkpoint {
    fn encode(&self) -> Vec<u8> {
        let mut w = Writer::default();
        w.map(6).f(0).u64(FORMAT_VERSION).f(1).bytes(&self.identity.owner.0).f(2).bytes(&self.identity.vault.0);
        w.f(3).bytes(&self.head.0).f(4).u64(self.established.into());
        w.f(5).array(self.next.iter().len());
        if let Some(n) = &self.next {
            w.map(3).f(0).bytes(&n.identity.owner.0).f(1).bytes(&n.identity.vault.0).f(2).bytes(&n.head.0);
        }
        w.finish_public()
    }

    fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader::new(bytes, MAX)?;
        // The version first, as in every envelope.
        let fields = r.map_len(usize::MAX)?;
        check_version(r.f(0)?.u64()?)?;
        if fields != 6 {
            return Err(VaultError::IntegrityFailure);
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
        Ok(Checkpoint { identity: VaultIdentity { owner, vault }, head, established, next })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Successor {
    pub identity: VaultIdentity,
    pub head: Digest,
}

/// `CheckpointUnavailable` is every failure that says nothing about the note itself. Only a note that
/// is certainly not there counts as missing.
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

pub fn place_folder(root: &Path, place: PlaceId) -> PathBuf {
    root.join("vaults").join(place.to_string())
}

impl<C: CheckpointStore + ?Sized> CheckpointStore for Box<C> {
    fn load(&self) -> Result<Option<Checkpoint>> {
        (**self).load()
    }
    fn save(&mut self, checkpoint: &Checkpoint) -> Result<()> {
        (**self).save(checkpoint)
    }
}
