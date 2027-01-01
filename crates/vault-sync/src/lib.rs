//! Sync between devices through a server that is not trusted (docs/adr/0008-sync.md).
//!
//! No I/O. A `Replica` is what one device has accepted so far. It is made only of messages that were signed by
//! a device allowed to write them, so the server can hold messages back but cannot invent, change, mix or
//! drop one from the middle without being noticed.
//!
//! **Trial.** `FORMAT` is 0, and a later version may refuse all of this. Only for what can be replaced.

mod client;
mod ledger;
mod pair;
mod replica;
mod spare;
mod tidy;
mod wire;

pub use client::{Client, Outcome, Placed, Post, Request, Room};
pub use ledger::{Ledger, Local, Plan};
pub use pair::{Applicant, Guest, Invitation, Joining, Places};
pub use replica::{Checkpoint, Edit, History, Received, Replica, Version};
pub use spare::{Opening, Reached, Spare, SpareRequest, SpareWhat};
pub use wire::{Mark, Member, Role, VersionId};

use sha2::{Digest as _, Sha256};
use vault_crypto::{Entropy, Key, ServerAccess, hybrid::*};
use vault_format::cbor::Writer;
use vault_types::{Digest, ItemId, VaultError};
use zeroize::Zeroizing;

pub const FORMAT: u64 = 0;
/// HPKE with X-Wing, HKDF-SHA256 and ChaCha20-Poly1305; MLDSA65-Ed25519-SHA512; and for what is inside,
/// the sealing of `vault-crypto`. Another suite gets another number. There is no fallback.
pub const SUITE: u64 = 1;

pub mod limits {
    pub const DEVICES: usize = 32;
    /// Of all changes in one message, before padding. Room for the largest item.
    pub const CHANGES: usize = vault_types::limits::ITEM_PLAIN + 64 * 1024;
    pub const CHANGE_COUNT: usize = 1000;
    pub const REPLACES: usize = 64;
    /// Of a whole message.
    pub const MESSAGE: usize = CHANGES + CHANGES / 8 + 64 * 1024;
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SyncError {
    /// It builds on something that is not here yet. Fetch more and try again. If that never helps, the
    /// server is holding something back.
    Missing,
    /// Wrong, and it will never become right. Nothing was changed.
    Refused,
    /// Correctly signed, but it cannot be true together with what was accepted earlier: a device was copied,
    /// its keys were stolen, or the server shows different things to different devices. Until the owner has
    /// looked, the list of devices stays as it is.
    Conflicting,
    /// Made by a later version, or by one that this one does not know. No weaker way is tried.
    Unsupported,
    /// This device may not do that, or no longer.
    NotAllowed,
    /// Too large, or no randomness.
    Vault(VaultError),
}

impl std::fmt::Display for SyncError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self, f)
    }
}
impl std::error::Error for SyncError {}

/// For things that came from outside.
fn refused(e: VaultError) -> SyncError {
    if e == VaultError::UnsupportedFormat { SyncError::Unsupported } else { SyncError::Refused }
}

pub type Result<T, E = SyncError> = std::result::Result<T, E>;

/// The keys of one device. They never leave it, and are not in any backup.
pub struct Device {
    sign: SigningKey,
    open: OpeningKey,
    access: Key<ServerAccess>,
    keys: PublicKeys,
}

#[derive(Clone, PartialEq, Eq)]
pub struct PublicKeys {
    pub sign: VerifyingKey,
    pub deliver: DeliveryKey,
    /// Digest of the password that this device shows to the server, which lets in only those in the list.
    /// It protects nothing that is sealed: it spares the server strangers, and cuts off removed devices.
    pub access: Digest,
}

impl PublicKeys {
    /// A device is named after its keys, so nobody can put other keys under the same name.
    pub fn id(&self) -> Digest {
        hash("gluon-sync-device", &[self.sign.as_bytes(), self.deliver.as_bytes(), &self.access.0])
    }
}

impl Device {
    pub fn generate(rng: &dyn Entropy) -> Result<Self> {
        let made = || Self::with(SigningKey::generate(rng)?, OpeningKey::generate(rng)?, Key::generate(rng)?);
        made().map_err(SyncError::Vault)
    }

    fn with(sign: SigningKey, open: OpeningKey, access: Key<ServerAccess>) -> Result<Self, VaultError> {
        // The server makes it too, so it is a plain digest of 32 random bytes.
        let digest = Digest(Sha256::digest(*access.expose()).into());
        let keys = PublicKeys { sign: sign.public(), deliver: open.public()?, access: digest };
        Ok(Self { sign, open, access, keys })
    }

    /// For the server, and for nobody else.
    pub fn access(&self) -> Zeroizing<[u8; 32]> {
        self.access.expose()
    }

    pub fn public(&self) -> &PublicKeys {
        &self.keys
    }

    /// The same device in another group. What it signs names the group, so nothing counts in both.
    pub fn again(&self) -> Result<Self> {
        Self::from_bytes(&self.expose())
    }

    /// For keeping it on this device only, sealed with a key of the local vault.
    pub fn expose(&self) -> Zeroizing<Vec<u8>> {
        Zeroizing::new([&self.sign.expose()[..], &self.open.expose()[..], &self.access.expose()[..]].concat())
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let (sign, rest) = bytes.split_at_checked(64).ok_or(SyncError::Refused)?;
        let (open, access) = rest.split_at_checked(32).ok_or(SyncError::Refused)?;
        let read = || Self::with(SigningKey::from_bytes(sign)?, OpeningKey::from_bytes(open)?, Key::from_bytes(access)?);
        read().map_err(refused)
    }
}

/// Each use has a label of its own, and the parts cannot run into each other.
fn hash(label: &str, parts: &[&[u8]]) -> Digest {
    let mut w = Writer::default();
    w.array(1 + parts.len()).text(label);
    for p in parts {
        w.bytes(p);
    }
    Digest(Sha256::digest(&*w.finish()).into())
}

/// A name for something that has none, the same on every device. Nobody can make it meet the name of an item
/// that is there already.
pub fn named(label: &str, parts: &[&[u8]]) -> ItemId {
    let mut name = [0; 16];
    name.copy_from_slice(&hash(label, parts).0[..16]);
    ItemId(name)
}

#[cfg(test)]
mod tests;
