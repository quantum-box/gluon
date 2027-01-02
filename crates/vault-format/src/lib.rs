//! Byte layouts: authenticated contexts, stored envelopes and encrypted payloads.
//! Decoding yields *declared* values. Callers compare them with what they expect before using a key.

pub mod cbor;
mod padding;
mod payload;
#[cfg(kani)]
mod proofs;

use cbor::{Reader, Writer};
pub use padding::{pad, pad_within, unpad, unpad_within};
pub use payload::{part, Allows, Auth, Entry, Field, Freshness, Http, ItemKind, ItemPayload, Manifest, Earlier, Origin, Part, Passkey, Piece, Receipt, Replaced, Rule, Shelf, Site, Totp, TotpHash};
use sha2::{Digest as _, Sha256};
use vault_types::format::{FORMAT_VERSION, KDF_ARGON2ID, SUITE_ID, check_version, label};
use vault_types::*;

/// The highest number for contents that this program knows. `rehearsal` stands in for the next version, so
/// that the first change is tried out before it is needed. No shipped program is built with it.
const KNOWN_SCHEMA: u64 = format::SCHEMA + cfg!(feature = "rehearsal") as u64;

const NONCE: usize = 24;
const TAG: usize = 16;

/// Nonce, ciphertext with tag, and a commitment that ties them to one key and one context.
#[derive(Clone, PartialEq, Eq)]
pub struct Sealed {
    pub nonce: [u8; NONCE],
    pub commitment: [u8; 32],
    pub ciphertext: Vec<u8>,
}

impl Sealed {
    fn write(&self, w: &mut Writer) {
        w.array(3).bytes(&self.nonce).bytes(&self.commitment).bytes(&self.ciphertext);
    }
    fn read(r: &mut Reader<'_>, max_plain: usize) -> Result<Self> {
        if r.array(3)? != 3 {
            return Err(VaultError::IntegrityFailure);
        }
        let (nonce, commitment) = (r.fixed()?, r.fixed()?);
        let ciphertext = r.bytes(max_plain + TAG)?.to_vec();
        Ok(Self { nonce, commitment, ciphertext })
    }
}

fn context(purpose: Purpose, fields: u64, id: &VaultIdentity) -> Writer {
    let mut w = Writer::with_capacity(256);
    w.map(6 + fields);
    w.f(0).text(label::CONTEXT).f(1).u64(FORMAT_VERSION).f(2).u64(SUITE_ID).f(3).u64(purpose as u64);
    w.f(4).bytes(&id.owner.0).f(5).bytes(&id.vault.0);
    w
}

/// The only accepted Argon2id settings. Stored as a number so a file cannot ask for others.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum KdfProfile {
    /// m = 65536 KiB, t = 3, p = 4
    Argon2idV1 = KDF_ARGON2ID,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct SlotContext {
    pub identity: VaultIdentity,
    pub root_epoch: u64,
    pub slot: SlotId,
    pub kind: SlotKind,
}

/// Either slot alone opens the vault: a second door, not a second lock.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum SlotKind {
    Password { kdf: KdfProfile, salt: [u8; 16] },
    /// Opened by a random 256-bit secret, so no slow hashing is needed.
    Recovery,
}

impl SlotContext {
    pub fn aad(&self) -> Vec<u8> {
        let (purpose, fields) = match self.kind {
            SlotKind::Password { .. } => (Purpose::PasswordRootSlot, 4),
            SlotKind::Recovery => (Purpose::RecoveryRootSlot, 2),
        };
        let mut w = context(purpose, fields, &self.identity);
        w.f(6).u64(self.root_epoch).f(7).bytes(&self.slot.0);
        if let SlotKind::Password { kdf, salt } = &self.kind {
            w.f(8).u64(*kdf as u64).f(9).bytes(salt);
        }
        w.finish_public()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct ItemKeyContext {
    pub identity: VaultIdentity,
    pub item: ItemId,
    pub item_epoch: u64,
    pub item_key: KeyId,
}

impl ItemKeyContext {
    pub fn aad(&self) -> Vec<u8> {
        let mut w = context(Purpose::ItemKeyWrap, 3, &self.identity);
        w.f(6).bytes(&self.item.0).f(7).u64(self.item_epoch).f(8).bytes(&self.item_key.0);
        w.finish_public()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct ContentContext {
    pub key: ItemKeyContext,
    pub revision: RevisionId,
    pub content_key: KeyId,
    /// How to read the item: `format::SCHEMA` or an older one.
    pub schema: u64,
}

impl ContentContext {
    fn aad(&self, purpose: Purpose) -> Vec<u8> {
        let k = &self.key;
        let mut w = context(purpose, 6, &k.identity);
        w.f(6).bytes(&k.item.0).f(7).u64(k.item_epoch).f(8).bytes(&k.item_key.0);
        w.f(9).bytes(&self.revision.0).f(10).bytes(&self.content_key.0).f(11).u64(self.schema);
        w.finish_public()
    }
    pub fn wrap_aad(&self) -> Vec<u8> {
        self.aad(Purpose::ContentKeyWrap)
    }
    pub fn payload_aad(&self) -> Vec<u8> {
        self.aad(Purpose::ItemPayload)
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct ManifestContext {
    pub identity: VaultIdentity,
    pub root_epoch: u64,
    pub commit: CommitId,
    pub sequence: u64,
    pub previous: Option<Digest>,
    /// What a program must know to use this vault. Never goes down.
    pub schema: u64,
}

impl ManifestContext {
    fn aad(&self, purpose: Purpose) -> Vec<u8> {
        let mut w = context(purpose, 5, &self.identity);
        self.write_tail(&mut w, 6);
        w.f(10).u64(self.schema);
        w.finish_public()
    }
    fn write_tail(&self, w: &mut Writer, k: u64) {
        w.f(k).u64(self.root_epoch).f(k + 1).bytes(&self.commit.0).f(k + 2).u64(self.sequence);
        w.f(k + 3).bytes(self.previous.as_ref().map_or(&[], |d| &d.0));
    }
    pub fn wrap_aad(&self) -> Vec<u8> {
        self.aad(Purpose::ManifestKeyWrap)
    }
    pub fn payload_aad(&self) -> Vec<u8> {
        self.aad(Purpose::ManifestPayload)
    }
}

/// The context of keys kept between unlocks. `purpose` tells the two apart.
pub fn device_aad(purpose: Purpose, identity: &VaultIdentity, root_epoch: u64) -> Vec<u8> {
    let mut w = context(purpose, 1, identity);
    w.f(6).u64(root_epoch);
    w.finish_public()
}

/// The two working keys, sealed under a device secret, for a program that is ended too often to keep them in
/// memory. Not part of the lasting format: a program that cannot read one asks for the password again.
pub struct DeviceKeys {
    pub identity: VaultIdentity,
    pub items: Sealed,
    pub manifest: Sealed,
}

impl DeviceKeys {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = Writer::with_capacity(320);
        w.map(5).f(0).u64(FORMAT_VERSION).f(1).bytes(&self.identity.owner.0).f(2).bytes(&self.identity.vault.0);
        self.items.write(w.f(3));
        self.manifest.write(w.f(4));
        w.finish_public()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader::new(bytes, 512)?;
        let fields = r.map_len(usize::MAX)?;
        check_version(r.f(0)?.u64()?)?;
        if fields != 5 {
            return Err(VaultError::IntegrityFailure);
        }
        let identity = VaultIdentity { owner: OwnerId(r.f(1)?.fixed()?), vault: VaultId(r.f(2)?.fixed()?) };
        let (items, manifest) = (Sealed::read(r.f(3)?, 32)?, Sealed::read(r.f(4)?, 32)?);
        r.end()?;
        Ok(Self { identity, items, manifest })
    }
}

/// The two working keys, sealed under what the owner's own passkey makes of `salt`. Like `DeviceKeys` it stays on
/// this device and is not part of the lasting format.
pub struct PasskeyKeys {
    pub identity: VaultIdentity,
    /// Which passkey to ask for, as it named itself.
    pub credential: Vec<u8>,
    /// New for each box, so that an earlier answer of the same passkey does not open a later one.
    pub salt: [u8; 32],
    pub items: Sealed,
    pub manifest: Sealed,
}

impl PasskeyKeys {
    /// WebAuthn allows 1023 bytes. Those of real passkeys have 16 to 64.
    pub const CREDENTIAL: usize = 1023;
    pub const MAX: usize = Self::CREDENTIAL + 512;

    /// What both seals vouch for, so that no part can be taken from another box.
    pub fn aad(purpose: Purpose, identity: &VaultIdentity, root_epoch: u64, credential: &[u8], salt: &[u8; 32]) -> Vec<u8> {
        let mut w = context(purpose, 3, identity);
        w.f(6).u64(root_epoch).f(7).bytes(credential).f(8).bytes(salt);
        w.finish_public()
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = Writer::with_capacity(Self::MAX);
        w.map(7).f(0).u64(FORMAT_VERSION).f(1).bytes(&self.identity.owner.0).f(2).bytes(&self.identity.vault.0);
        self.items.write(w.f(3).bytes(&self.credential).f(4).bytes(&self.salt).f(5));
        self.manifest.write(w.f(6));
        w.finish_public()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader::new(bytes, Self::MAX)?;
        let fields = r.map_len(usize::MAX)?;
        check_version(r.f(0)?.u64()?)?;
        if fields != 7 {
            return Err(VaultError::IntegrityFailure);
        }
        let identity = VaultIdentity { owner: OwnerId(r.f(1)?.fixed()?), vault: VaultId(r.f(2)?.fixed()?) };
        let (credential, salt) = (r.f(3)?.bytes(Self::CREDENTIAL)?.to_vec(), r.f(4)?.fixed()?);
        let (items, manifest) = (Sealed::read(r.f(5)?, 32)?, Sealed::read(r.f(6)?, 32)?);
        r.end()?;
        Ok(Self { identity, credential, salt, items, manifest })
    }
}

/// Input to key derivation. Separate label, so it can never equal an AEAD context.
pub fn derive_info(usage: &str, identity: &VaultIdentity, root_epoch: u64, slot: Option<SlotId>) -> Vec<u8> {
    let mut w = Writer::with_capacity(128);
    w.map(8).f(0).text(label::DERIVE).f(1).u64(FORMAT_VERSION).f(2).u64(SUITE_ID).f(3).text(usage);
    w.f(4).bytes(&identity.owner.0).f(5).bytes(&identity.vault.0).f(6).u64(root_epoch);
    w.f(7).bytes(slot.as_ref().map_or(&[], |s| &s.0));
    w.finish_public()
}

/// Kinds of stored object, each with its own digest domain and declared in its envelope.
#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u64)]
pub enum ObjectKind {
    Bootstrap = 1,
    ItemKey = 2,
    ItemVersion = 3,
    Manifest = 4,
    Archive = 5,
}

pub fn digest(kind: ObjectKind, envelope: &[u8]) -> Digest {
    let mut w = Writer::with_capacity(envelope.len() + 40);
    w.array(3).text(label::DIGEST).u64(kind as u64).bytes(envelope);
    Digest(Sha256::digest(&*w.finish()).into())
}

fn open_envelope<'a>(bytes: &'a [u8], kind: ObjectKind, fields: u64, max: usize) -> Result<Reader<'a>> {
    let mut r = Reader::new(bytes, max)?;
    // The version comes first: a later one may have more fields, and must not look like damage.
    let found = r.map_len(usize::MAX)? as u64;
    check_version(r.f(0)?.u64()?)?;
    if r.f(1)?.u64()? != SUITE_ID {
        return Err(VaultError::UnsupportedFormat);
    }
    if found != 3 + fields || r.f(2)?.u64()? != kind as u64 {
        return Err(VaultError::IntegrityFailure);
    }
    Ok(r)
}

fn read_schema(r: &mut Reader<'_>) -> Result<u64> {
    match r.u64()? {
        0 => Err(VaultError::IntegrityFailure),
        n if n > KNOWN_SCHEMA => Err(VaultError::UnsupportedFormat),
        n => Ok(n),
    }
}

fn start_envelope(kind: ObjectKind, fields: u64) -> Writer {
    let mut w = Writer::default();
    w.map(3 + fields).f(0).u64(FORMAT_VERSION).f(1).u64(SUITE_ID).f(2).u64(kind as u64);
    w
}

fn read_identity(r: &mut Reader<'_>) -> Result<VaultIdentity> {
    Ok(VaultIdentity { owner: OwnerId(r.f(3)?.fixed()?), vault: VaultId(r.f(4)?.fixed()?) })
}

pub struct RootSlot {
    pub context: SlotContext,
    pub root: Sealed,
}

/// Read before unlocking, so everything here is untrusted until the manifest vouches for its digest.
pub struct Bootstrap {
    pub identity: VaultIdentity,
    pub root_epoch: u64,
    pub slots: Vec<RootSlot>,
}

impl Bootstrap {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = start_envelope(ObjectKind::Bootstrap, 4);
        w.f(3).bytes(&self.identity.owner.0).f(4).bytes(&self.identity.vault.0).f(5).u64(self.root_epoch);
        w.f(6).array(self.slots.len());
        for s in &self.slots {
            let c = &s.context;
            match &c.kind {
                SlotKind::Password { kdf, salt } => {
                    w.map(5).f(0).bytes(&c.slot.0).f(1).u64(Purpose::PasswordRootSlot as u64);
                    w.f(2).u64(*kdf as u64).f(3).bytes(salt).f(4);
                }
                SlotKind::Recovery => {
                    w.map(3).f(0).bytes(&c.slot.0).f(1).u64(Purpose::RecoveryRootSlot as u64).f(2);
                }
            }
            s.root.write(&mut w);
        }
        w.finish_public()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = open_envelope(bytes, ObjectKind::Bootstrap, 4, limits::BOOTSTRAP)?;
        let identity = read_identity(&mut r)?;
        let root_epoch = r.f(5)?.u64()?;
        let n = r.f(6)?.array(limits::SLOTS)?;
        let mut slots: Vec<RootSlot> = Vec::with_capacity(n);
        for _ in 0..n {
            let fields = r.map_len(usize::MAX)?; // of a kind that may be from a later version
            let slot = SlotId(r.f(0)?.fixed()?);
            const PASSWORD: u64 = Purpose::PasswordRootSlot as u64;
            const RECOVERY: u64 = Purpose::RecoveryRootSlot as u64;
            let purpose = r.f(1)?.u64()?;
            if !matches!(purpose, PASSWORD | RECOVERY) || purpose == PASSWORD && r.f(2)?.u64()? != KDF_ARGON2ID {
                return Err(VaultError::UnsupportedFormat);
            }
            let (kind, sealed_at) = match (purpose, fields) {
                (PASSWORD, 5) => (SlotKind::Password { kdf: KdfProfile::Argon2idV1, salt: r.f(3)?.fixed()? }, 4),
                (RECOVERY, 3) => (SlotKind::Recovery, 2),
                _ => return Err(VaultError::IntegrityFailure),
            };
            if slots.last().is_some_and(|p| p.context.slot >= slot) {
                return Err(VaultError::IntegrityFailure);
            }
            let root = Sealed::read(r.f(sealed_at)?, 32)?;
            let context = SlotContext { identity, root_epoch, slot, kind };
            slots.push(RootSlot { context, root });
        }
        r.end()?;
        let recovery = slots.iter().filter(|s| s.context.kind == SlotKind::Recovery).count();
        if slots.len() - recovery != 1 || recovery > 1 {
            return Err(VaultError::IntegrityFailure);
        }
        Ok(Self { identity, root_epoch, slots })
    }
}

pub struct ItemKeyEnvelope {
    pub context: ItemKeyContext,
    pub key: Sealed,
}

impl ItemKeyEnvelope {
    pub fn encode(&self) -> Vec<u8> {
        let c = &self.context;
        let mut w = start_envelope(ObjectKind::ItemKey, 6);
        w.f(3).bytes(&c.identity.owner.0).f(4).bytes(&c.identity.vault.0).f(5).bytes(&c.item.0);
        w.f(6).u64(c.item_epoch).f(7).bytes(&c.item_key.0).f(8);
        self.key.write(&mut w);
        w.finish_public()
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = open_envelope(bytes, ObjectKind::ItemKey, 6, 1024)?;
        let identity = read_identity(&mut r)?;
        let context = ItemKeyContext {
            identity,
            item: ItemId(r.f(5)?.fixed()?),
            item_epoch: r.f(6)?.u64()?,
            item_key: KeyId(r.f(7)?.fixed()?),
        };
        let key = Sealed::read(r.f(8)?, 32)?;
        r.end()?;
        Ok(Self { context, key })
    }
}

pub struct ItemVersionEnvelope {
    pub context: ContentContext,
    pub key: Sealed,
    pub payload: Sealed,
}

impl ItemVersionEnvelope {
    pub fn encode(&self) -> Vec<u8> {
        let (c, k) = (&self.context, &self.context.key);
        let mut w = start_envelope(ObjectKind::ItemVersion, 10);
        w.f(3).bytes(&k.identity.owner.0).f(4).bytes(&k.identity.vault.0).f(5).bytes(&k.item.0);
        w.f(6).u64(k.item_epoch).f(7).bytes(&k.item_key.0).f(8).bytes(&c.revision.0);
        w.f(9).bytes(&c.content_key.0).f(10).u64(c.schema).f(11);
        self.key.write(&mut w);
        w.f(12);
        self.payload.write(&mut w);
        w.finish_public()
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = open_envelope(bytes, ObjectKind::ItemVersion, 10, limits::ITEM_ENVELOPE)?;
        let identity = read_identity(&mut r)?;
        let key = ItemKeyContext {
            identity,
            item: ItemId(r.f(5)?.fixed()?),
            item_epoch: r.f(6)?.u64()?,
            item_key: KeyId(r.f(7)?.fixed()?),
        };
        let context = ContentContext {
            key,
            revision: RevisionId(r.f(8)?.fixed()?),
            content_key: KeyId(r.f(9)?.fixed()?),
            schema: read_schema(r.f(10)?)?,
        };
        let key = Sealed::read(r.f(11)?, 32)?;
        let payload = Sealed::read(r.f(12)?, limits::ITEM_PLAIN)?;
        r.end()?;
        Ok(Self { context, key, payload })
    }
}

pub struct ManifestEnvelope {
    pub context: ManifestContext,
    pub key: Sealed,
    pub payload: Sealed,
}

impl ManifestEnvelope {
    pub fn encode(&self) -> Vec<u8> {
        let c = &self.context;
        let mut w = start_envelope(ObjectKind::Manifest, 9);
        w.f(3).bytes(&c.identity.owner.0).f(4).bytes(&c.identity.vault.0);
        c.write_tail(&mut w, 5);
        w.f(9).u64(c.schema).f(10);
        self.key.write(&mut w);
        w.f(11);
        self.payload.write(&mut w);
        w.finish_public()
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = open_envelope(bytes, ObjectKind::Manifest, 9, limits::MANIFEST + 1024)?;
        let identity = read_identity(&mut r)?;
        let root_epoch = r.f(5)?.u64()?;
        let commit = CommitId(r.f(6)?.fixed()?);
        let sequence = r.f(7)?.u64()?;
        let previous = match r.f(8)?.bytes(32)? {
            [] => None,
            d => Some(Digest(d.try_into().map_err(|_| VaultError::IntegrityFailure)?)),
        };
        let schema = read_schema(r.f(9)?)?;
        let key = Sealed::read(r.f(10)?, 32)?;
        let payload = Sealed::read(r.f(11)?, limits::MANIFEST)?;
        r.end()?;
        let context = ManifestContext { identity, root_epoch, commit, sequence, previous, schema };
        Ok(Self { context, key, payload })
    }
}

/// First frame of a backup file. Only a claim until the manifest inside confirms it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct ArchiveHeader {
    pub identity: VaultIdentity,
    pub head: Digest,
    pub items: u64,
}

impl ArchiveHeader {
    /// Also for every later version: a larger one would look like something else.
    pub const MAX: usize = 256;

    pub fn encode(&self) -> Vec<u8> {
        let mut w = start_envelope(ObjectKind::Archive, 4);
        w.f(3).bytes(&self.identity.owner.0).f(4).bytes(&self.identity.vault.0);
        w.f(5).bytes(&self.head.0).f(6).u64(self.items);
        w.finish_public()
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = open_envelope(bytes, ObjectKind::Archive, 4, Self::MAX)?;
        let identity = read_identity(&mut r)?;
        let header = Self { identity, head: Digest(r.f(5)?.fixed()?), items: r.f(6)?.u64()? };
        r.end()?;
        Ok(header)
    }
}

#[cfg(test)]
mod tests;
