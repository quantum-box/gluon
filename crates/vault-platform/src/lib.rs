//! The trust checkpoint: a note, kept outside the database, of the last state this device accepted.

#[cfg(any(feature = "file-notes", target_os = "android"))]
mod files;
#[cfg(any(target_os = "macos", target_os = "ios"))]
mod keychain;

#[cfg(any(feature = "file-notes", target_os = "android"))]
pub use files::{FileCheckpoint, FileRegistry};
#[cfg(any(target_os = "macos", target_os = "ios"))]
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

#[cfg(test)]
mod tests {
    use super::*;

    /// Byte for byte: `vectors/` holds no note of a creation or a replacement that is still going on, and one of
    /// those must be understood after an update as well.
    #[test]
    fn a_note_is_written_as_in_version_1() {
        let identity = |n| VaultIdentity { owner: OwnerId([n; 16]), vault: VaultId([n + 1; 16]) };
        let mut note = Checkpoint { identity: identity(1), head: Digest([3; 32]), established: false, next: None };
        let start = [&[0xa6, 0, 1, 1, 0x50][..], &[1; 16], &[2, 0x50], &[2; 16], &[3, 0x58, 32], &[3; 32]].concat();
        let same = |note: &Checkpoint, end: &[u8]| {
            let bytes = [&start[..], end].concat();
            assert_eq!(note.encode(), bytes);
            assert_eq!(Checkpoint::decode(&bytes), Ok(*note));
        };
        same(&note, &[4, 0, 5, 0x80]);
        note.established = true;
        same(&note, &[4, 1, 5, 0x80]);
        note.next = Some(Successor { identity: identity(4), head: Digest([6; 32]) });
        same(&note, &[&[4, 1, 5, 0x81, 0xa3, 0, 0x50][..], &[4; 16], &[1, 0x50], &[5; 16], &[2, 0x58, 32], &[6; 32]].concat());
    }
}
