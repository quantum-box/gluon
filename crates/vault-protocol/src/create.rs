//! Building a new vault, empty or from a verified backup. Nothing appears under the final
//! name until the finished file has been reopened and read back in full.

use crate::sealing::*;
use std::collections::BTreeMap;
use std::path::Path;
use vault_crypto::*;
use vault_format::*;
use vault_platform::{Checkpoint, CheckpointStore};
use vault_store::{Stage, Staging, Storage};
use vault_types::*;

/// Seals items into a new database under new keys.
pub(crate) struct Seeder<'a, T: Stage> {
    stage: T,
    keys: RootKeys,
    identity: VaultIdentity,
    rng: &'a dyn Entropy,
    items: BTreeMap<ItemId, Entry>,
    /// The highest that any of them needs.
    schema: u64,
}

impl<'a, T: Stage> Seeder<'a, T> {
    pub fn new(stage: T, root: &Key<RootSeed>, identity: VaultIdentity, rng: &'a dyn Entropy) -> Self {
        Self { stage, keys: root_keys(root, &identity), identity, rng, items: BTreeMap::new(), schema: format::FIRST_SCHEMA }
    }

    pub fn add(&mut self, item: ItemId, payload: &ItemPayload) -> Result<()> {
        let (key, wrapped) = new_item_key(self.rng, &self.keys.items, self.identity, item)?;
        let (entry, version) = seal_version(self.rng, &key, payload.schema(), &payload.encode()?)?;
        self.schema = self.schema.max(payload.schema());
        self.stage.add(&wrapped)?;
        self.stage.add(&version)?;
        if self.items.insert(item, entry).is_some() {
            return Err(VaultError::RandomUnavailable);
        }
        Ok(())
    }

    /// Writes the first manifest and hands back the stage with its contents reopened from scratch.
    pub fn finish(mut self, bootstrap: &[u8], origin: Option<Origin>) -> Result<(T, T::Db, Digest)> {
        let manifest =
            Manifest { bootstrap: digest(ObjectKind::Bootstrap, bootstrap), items: self.items, receipts: vec![], origin };
        let first = ManifestContext {
            identity: self.identity,
            root_epoch: ROOT_EPOCH,
            commit: CommitId(random(self.rng)?),
            sequence: 0,
            previous: None,
            schema: self.schema,
        };
        let object = seal_manifest(self.rng, &self.keys.manifest, first, &manifest)?;
        self.stage.add(&object)?;
        let written = self.stage.finish(bootstrap, &object.digest)?;
        Ok((self.stage, written, object.digest))
    }
}

pub(crate) fn new_identity(rng: &dyn Entropy) -> Result<VaultIdentity> {
    Ok(VaultIdentity { owner: OwnerId(random(rng)?), vault: VaultId(random(rng)?) })
}

/// Slow, by design.
pub(crate) fn password_slot(rng: &dyn Entropy, identity: VaultIdentity, root: &Key<RootSeed>, password: &[u8]) -> Result<RootSlot> {
    let (kdf, salt) = (KdfProfile::Argon2idV1, random(rng)?);
    let kind = SlotKind::Password { kdf, salt };
    let context = SlotContext { identity, root_epoch: ROOT_EPOCH, slot: SlotId(random(rng)?), kind };
    let root = password_kek(&context, kdf, &salt, password)?.wrap(rng, &context.aad(), root)?;
    Ok(RootSlot { context, root })
}

pub(crate) fn recovery_slot(rng: &dyn Entropy, identity: VaultIdentity, root: &Key<RootSeed>, secret: &Key<RecoverySecret>) -> Result<RootSlot> {
    let context = SlotContext { identity, root_epoch: ROOT_EPOCH, slot: SlotId(random(rng)?), kind: SlotKind::Recovery };
    let root = recovery_kek(&context, secret).wrap(rng, &context.aad(), root)?;
    Ok(RootSlot { context, root })
}

/// Creates an empty, locked vault. Safe to repeat if interrupted; never overwrites an existing one.
pub fn create(path: &Path, checkpoint: &mut impl CheckpointStore, password: &[u8], rng: &dyn Entropy) -> Result<()> {
    build(path, checkpoint, password, rng, |_| Ok(None))
}

pub(crate) fn build(
    path: &Path,
    checkpoint: &mut impl CheckpointStore,
    password: &[u8],
    rng: &dyn Entropy,
    fill: impl FnOnce(&mut Seeder<'_, Staging>) -> Result<Option<Origin>>,
) -> Result<()> {
    // True if an earlier attempt claimed the name and got no further (see `place`).
    let claimed = |checkpoint: &mut dyn CheckpointStore| {
        let note = checkpoint.load()?;
        match std::fs::symlink_metadata(path) {
            _ if note.is_some_and(|c| c.established) => Err(VaultError::AlreadyExists),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Ok(m) if m.is_file() && m.len() == 0 && note.is_some() => Ok(true),
            Ok(_) => Err(VaultError::AlreadyExists),
            Err(_) => Err(VaultError::Storage),
        }
    };
    claimed(checkpoint)?;
    let identity = new_identity(rng)?;
    let root: Key<RootSeed> = Key::generate(rng)?;
    let slots = vec![password_slot(rng, identity, &root, password)?];
    let bootstrap = Bootstrap { identity, root_epoch: ROOT_EPOCH, slots }.encode();
    let staging = Staging::begin(path)?;
    // Again: someone else may have created one before we got the lock.
    if claimed(checkpoint)? {
        std::fs::remove_file(path).map_err(|_| VaultError::Storage)?;
    }
    let mut seeder = Seeder::new(staging, &root, identity, rng);
    drop(root);
    let origin = fill(&mut seeder)?;
    let count = seeder.items.len();
    let (staging, written, head) = seeder.finish(&bootstrap, origin)?;

    // Read everything back from the file, starting again from the password.
    let snapshot = Snapshot::open(&written, Credential::Password(password))?;
    if snapshot.context.identity != identity || snapshot.head != head || snapshot.verify_items(&written)? != count {
        return Err(VaultError::IntegrityFailure);
    }
    drop((snapshot, written));

    // Note what is about to be placed, so a crash here is distinguishable from a lost checkpoint.
    let mut note = Checkpoint { identity, head, established: false, next: None };
    checkpoint.save(&note)?;
    staging.place(path)?;
    note.established = true;
    let saved = checkpoint.save(&note);
    drop(staging); // the lock: until now, nobody may move the new vault past this note
    saved
}

/// One authenticated state of a vault, opened without relying on any earlier unlock.
pub(crate) struct Snapshot {
    pub keys: RootKeys,
    pub context: ManifestContext,
    pub manifest: Manifest,
    pub head: Digest,
}

impl Snapshot {
    pub fn open(store: &impl Storage, credential: Credential<'_>) -> Result<Self> {
        let bytes = store.bootstrap()?;
        let b = Bootstrap::decode(&bytes)?;
        let keys = root_keys(&open_root(&b, credential)?, &b.identity);
        let head = store.head()?;
        Self::with_keys(keys, &b.identity, &bytes, head, &store.object(&head, MANIFEST_MAX)?)
    }

    pub fn with_keys(keys: RootKeys, id: &VaultIdentity, bootstrap: &[u8], head: Digest, manifest: &[u8]) -> Result<Self> {
        let (context, manifest) = open_manifest(&keys.manifest, id, &head, manifest)?;
        if manifest.bootstrap != digest(ObjectKind::Bootstrap, bootstrap) {
            return Err(VaultError::IntegrityFailure);
        }
        Ok(Self { keys, context, manifest, head })
    }

    pub fn verify_items(&self, store: &impl Storage) -> Result<usize> {
        for (id, e) in &self.manifest.items {
            read_item(store, &self.keys.items, self.context.identity, *id, e)?;
        }
        Ok(self.manifest.items.len())
    }
}
