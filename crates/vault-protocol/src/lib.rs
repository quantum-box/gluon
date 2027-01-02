//! The only component that holds keys: creation, unlocking, reading, writing, recovery and locking.

mod backup;
mod create;
mod device;
mod passkey;
mod rescue;
mod rotate;
mod rules;
mod sealing;

pub use backup::{Reach, Report, backup_header, restore, verify_aside, verify_backup, write_aside};
pub use create::create;
pub use passkey::NewPasskey;
pub use rescue::{Found, examine, rescue};
pub use rotate::NewRotation;
pub use sealing::{Credential, Route};

use create::Snapshot;
use device::DeviceBox;
use rules::Standing;
use sealing::*;
use std::borrow::Borrow;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use vault_crypto::*;
use vault_format::*;
use vault_platform::{Checkpoint, CheckpointStore};
use vault_store::{Change, Object, Storage, Store};
use vault_types::*;
use zeroize::Zeroizing;

/// Proof of one unlock. Useless after a lock, a restart, or with another vault.
pub struct Session {
    instance: [u8; 16],
    generation: u64,
}

struct Open {
    snapshot: Snapshot,
    /// Earlier lists still stored, oldest first. They prove succession if saves of the checkpoint
    /// were lost, so there are as many as `rules::require_successor` would follow.
    ancestors: Vec<Digest>,
    /// The database is ahead of the checkpoint.
    pending: bool,
    /// The checkpoint announces a replacement, but this is the old vault.
    interrupted: bool,
    /// This unlock found the announced replacement in place.
    replaced: bool,
    /// The pieces of files that were read since this unlock, so that looking through all items does not decrypt
    /// every file each time.
    filed: Mutex<BTreeMap<ItemId, (RevisionId, Arc<Filed>)>>,
}

/// What an item says that holds a piece of a file, without the piece itself.
#[derive(Debug)]
pub struct Filed {
    /// The items that the file belongs to have the same.
    pub binder: Option<[u8; 16]>,
    pub file: [u8; 16],
    pub index: u64,
    pub total: u64,
    /// Of this piece, in bytes.
    pub size: u64,
    /// Of the whole file.
    pub name: Zeroizing<String>,
}

#[allow(clippy::large_enum_variant)] // lives only while one item is looked at
pub enum Stored {
    Item(ItemPayload),
    /// `Vault::read` gives the piece.
    Piece(Arc<Filed>),
}

/// What the owner should be told after unlocking.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Status {
    Normal,
    /// The checkpoint could not be brought up to date. Reading works, writing waits. If keys were
    /// being replaced, that is not finished: someone could still put the old vault back.
    Unconfirmed,
    /// A replacement was announced but this is the old vault, with its old keys.
    Interrupted,
    /// This unlock finished a replacement that had stopped before its last step.
    Replaced,
}

pub struct Vault<S: Storage, C: CheckpointStore> {
    store: S,
    checkpoint: C,
    rng: Box<dyn Entropy>,
    instance: [u8; 16],
    generation: u64,
    open: Option<Open>,
    /// Outlives a lock, but not this process nor any change of the ways in.
    device: Option<DeviceBox>,
    /// About the password that opened it last, in memory only. None after a recovery code.
    hint: Option<PasswordHint>,
}

/// Everything the slow password step needs, detached so that locking never waits for it.
pub struct UnlockAttempt {
    generation: u64,
    instance: [u8; 16],
    bytes: Vec<u8>,
    bootstrap: Bootstrap,
}

pub struct UnlockResult {
    generation: u64,
    instance: [u8; 16],
    bytes: Vec<u8>,
    identity: VaultIdentity,
    keys: RootKeys,
    /// None: opened with the device secret.
    route: Option<Route>,
    device: Option<DeviceBox>,
    hint: Option<PasswordHint>,
}

impl UnlockResult {
    /// Makes a secret that opens this vault again until this process ends, if this unlock is accepted.
    /// Only a password earns one, or the passkey that was added with it: a recovery code is used when something has
    /// gone wrong.
    pub fn enroll_device(&mut self, rng: &dyn Entropy) -> Result<Key<DeviceSecret>> {
        if !matches!(self.route, Some(Route::Password | Route::Passkey)) {
            return Err(VaultError::UnlockFailed);
        }
        let (sealed, secret) = DeviceBox::seal(rng, self.identity, &self.keys)?;
        self.device = Some(sealed);
        Ok(secret)
    }
}

/// A recovery slot that is not in use yet. It must first be opened with the code as the owner has kept it.
pub struct NewRecovery {
    generation: u64,
    instance: [u8; 16],
    slot: RootSlot,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Saved {
    pub revision: RevisionId,
    /// False: stored safely, but further writes wait until the checkpoint catches up.
    pub anchored: bool,
}

impl UnlockAttempt {
    /// Slow by design for a password. May run on another thread.
    pub fn run(self, credential: Credential<'_>) -> Result<UnlockResult> {
        let identity = self.bootstrap.identity;
        let (root, hint) = open_root_hinted(&self.bootstrap, credential)?;
        let keys = root_keys(&root, &identity);
        let route = Some(credential.route());
        Ok(UnlockResult { generation: self.generation, instance: self.instance, bytes: self.bytes, identity, keys, route, device: None, hint })
    }
}

/// The note was made by a version that people store real secrets with, so its vault never came from a trial
/// version, whatever the file says. Its owner would be told that it only held dummies.
fn beside_a_note(e: VaultError) -> VaultError {
    if e == VaultError::TrialFormat { VaultError::IntegrityFailure } else { e }
}

impl<C: CheckpointStore> Vault<Store, C> {
    pub fn load(path: &Path, checkpoint: C, rng: Box<dyn Entropy>) -> Result<Self> {
        Self::new(Store::open(path)?, checkpoint, rng)
    }
}

impl<S: Storage, C: CheckpointStore> Vault<S, C> {
    pub fn new(store: S, checkpoint: C, rng: Box<dyn Entropy>) -> Result<Self> {
        Ok(Self { store, checkpoint, instance: random(&*rng)?, rng, generation: 0, open: None, device: None, hint: None })
    }

    pub fn begin_unlock(&mut self) -> Result<UnlockAttempt> {
        self.lock()?;
        let note = self.checkpoint.load()?.ok_or(VaultError::AnchorMissing)?;
        let bytes = self.store.bootstrap()?;
        let bootstrap = Bootstrap::decode(&bytes).map_err(beside_a_note)?;
        let announced = note.next.is_some_and(|n| n.identity == bootstrap.identity);
        if !(bootstrap.identity == note.identity || announced) || bootstrap.root_epoch != ROOT_EPOCH {
            return Err(VaultError::IntegrityFailure);
        }
        Ok(UnlockAttempt { generation: self.generation, instance: self.instance, bytes, bootstrap })
    }

    pub fn finish_unlock(&mut self, r: UnlockResult) -> Result<Session> {
        if r.generation != self.generation || r.instance != self.instance || self.open.is_some() {
            return Err(VaultError::SessionExpired);
        }
        let head = self.store.head()?;
        let (route, device, hint) = (r.route, r.device, r.hint);
        let snapshot =
            Snapshot::with_keys(r.keys, &r.identity, &r.bytes, head, &self.store.object(&head, MANIFEST_MAX)?).map_err(beside_a_note)?;
        for e in snapshot.manifest.items.values() {
            if !self.store.contains(&e.item_key_digest)? || !self.store.contains(&e.version_digest)? {
                return Err(VaultError::IntegrityFailure);
            }
        }
        let note = self.checkpoint.load()?.ok_or(VaultError::AnchorMissing)?;
        let next = note.next.map(|n| (n.identity, n.head));
        let standing = rules::standing((note.identity, note.head), next, (r.identity, head), || {
            if note.identity != r.identity {
                return Err(VaultError::IntegrityFailure);
            }
            self.require_successor(&snapshot, note.head)
        })?;
        let mut open = Open {
            ancestors: self.ancestors(&snapshot)?,
            snapshot,
            pending: match standing {
                Standing::Current => note.head != head || !note.established,
                Standing::Interrupted => false,
                Standing::Replacement => true,
            },
            interrupted: standing == Standing::Interrupted,
            replaced: standing == Standing::Replacement,
            filed: Mutex::default(),
        };
        if open.pending {
            open.pending = !Self::advance(&self.store, &mut self.checkpoint, &open);
        }
        // Each real credential starts afresh: whatever was enrolled before ends here.
        if route.is_some() {
            self.device = device;
        }
        // A passkey says nothing about the password, so what was known of it still holds.
        if matches!(route, Some(Route::Password | Route::Recovery)) {
            self.hint = hint;
        }
        self.open = Some(open);
        Ok(self.session())
    }

    fn session(&self) -> Session {
        Session { instance: self.instance, generation: self.generation }
    }

    pub fn unlock(&mut self, credential: Credential<'_>) -> Result<Session> {
        let result = self.begin_unlock()?.run(credential)?;
        self.finish_unlock(result)
    }

    /// Every check of a normal unlock still runs.
    pub fn unlock_device(&mut self, secret: &Key<DeviceSecret>) -> Result<Session> {
        let UnlockAttempt { generation, instance, bytes, bootstrap } = self.begin_unlock()?;
        let identity = bootstrap.identity;
        let keys = self.device.as_ref().ok_or(VaultError::NotFound)?.open(&identity, secret)?;
        self.finish_unlock(UnlockResult { generation, instance, bytes, identity, keys, route: None, device: None, hint: None })
    }

    /// The sealed half that this device holds, for a program that does not run all the time. Useless without the
    /// device secret. Whoever keeps it must throw it away when the ways in change, as is done here.
    pub fn device_box(&self) -> Option<Vec<u8>> {
        self.device.as_ref().map(DeviceBox::encode)
    }

    /// Like `unlock_device`, with a box that was kept outside.
    pub fn unlock_kept(&mut self, kept: &[u8], secret: &Key<DeviceSecret>) -> Result<Session> {
        self.device = Some(DeviceBox::decode(kept)?);
        let opened = self.unlock_device(secret);
        if opened.is_err() {
            self.device = None;
        }
        opened
    }

    /// For a device that is being added, to tell whether the same password was typed there.
    pub fn password_hint(&self, s: &Session) -> Result<Option<&PasswordHint>> {
        self.check(s)?;
        Ok(self.hint.as_ref())
    }

    /// Whether this password opens the vault. Slow. Unlike the hint, it is never wrong.
    pub fn is_password(&self, s: &Session, password: &[u8]) -> Result<bool> {
        let identity = self.check(s)?.snapshot.context.identity;
        let bootstrap = Bootstrap::decode(&self.store.bootstrap()?)?;
        if bootstrap.identity != identity {
            return Err(VaultError::SessionExpired);
        }
        match open_root(&bootstrap, Credential::Password(password)) {
            Ok(_) => Ok(true),
            Err(VaultError::UnlockFailed) => Ok(false),
            Err(e) => Err(e),
        }
    }

    pub fn forget_device(&mut self) {
        self.device = None;
    }

    pub fn device_enrolled(&self) -> bool {
        self.device.is_some()
    }

    /// Follows authenticated parent links back to the known head.
    fn require_successor(&self, s: &Snapshot, known: Digest) -> Result<()> {
        let mut context = s.context;
        rules::require_successor(s.head, known, |_| {
            let Some(parent) = context.previous else { return Ok(None) };
            if !self.store.contains(&parent)? {
                return Ok(None);
            }
            let bytes = self.store.object(&parent, MANIFEST_MAX)?;
            let (older, _) = open_manifest(&s.keys.manifest, &context.identity, &parent, &bytes)?;
            if older.sequence.checked_add(1) != Some(context.sequence) {
                return Err(VaultError::IntegrityFailure);
            }
            context = older;
            Ok(Some(parent))
        })
    }

    /// Finds what is still stored of the history. A damaged link only ends the search:
    /// history is not needed to read the vault, and `require_successor` judges it separately.
    fn ancestors(&self, s: &Snapshot) -> Result<Vec<Digest>> {
        let (mut found, mut at) = (Vec::new(), s.context.previous);
        while let Some(d) = at.filter(|_| found.len() < rules::MAX_CATCH_UP) {
            if !self.store.contains(&d)? {
                break;
            }
            found.push(d);
            let older = self.store.object(&d, MANIFEST_MAX).and_then(|b| open_manifest(&s.keys.manifest, &s.context.identity, &d, &b));
            at = older.ok().and_then(|(context, _)| context.previous);
        }
        found.reverse();
        Ok(found)
    }

    /// Names the open state as the last one accepted, but only once it cannot be undone.
    fn advance(store: &S, checkpoint: &mut C, open: &Open) -> bool {
        let s = &open.snapshot;
        let note = Checkpoint { identity: s.context.identity, head: s.head, established: true, next: None };
        store.settle().and_then(|()| checkpoint.save(&note)).is_ok()
    }

    /// Wipes every key. Results of an unlock already in progress will be refused.
    pub fn lock(&mut self) -> Result<()> {
        self.open = None;
        self.generation = rules::next_generation(self.generation)?;
        Ok(())
    }

    fn check(&self, s: &Session) -> Result<&Open> {
        let now = (&self.instance, self.generation);
        self.open
            .as_ref()
            .filter(|_| rules::session_is_current(self.open.is_some(), (&s.instance, s.generation), now))
            .ok_or(VaultError::SessionExpired)
    }

    pub fn items(&self, s: &Session) -> Result<Vec<ItemId>> {
        Ok(self.check(s)?.snapshot.manifest.items.keys().copied().collect())
    }

    pub fn status(&self, s: &Session) -> Result<Status> {
        let open = self.check(s)?;
        Ok(match (open.interrupted, open.pending, open.replaced) {
            (true, ..) => Status::Interrupted,
            (_, true, _) => Status::Unconfirmed,
            (_, _, true) => Status::Replaced,
            _ => Status::Normal,
        })
    }

    /// How many changes this vault has seen. Its only sign of age: no dates are stored.
    pub fn sequence(&self, s: &Session) -> Result<u64> {
        Ok(self.check(s)?.snapshot.context.sequence)
    }

    /// Which vault this is, and which state of it. Neither says anything about what is inside.
    pub fn identity(&self, s: &Session) -> Result<VaultIdentity> {
        Ok(self.check(s)?.snapshot.context.identity)
    }
    pub fn head(&self, s: &Session) -> Result<Digest> {
        Ok(self.check(s)?.snapshot.head)
    }

    /// Set when this vault was restored from a backup.
    pub fn origin(&self, s: &Session) -> Result<Option<Origin>> {
        Ok(self.check(s)?.snapshot.manifest.origin)
    }

    /// Known even for an item whose contents are damaged, so that it can still be deleted.
    pub fn revision(&self, s: &Session, item: ItemId) -> Result<RevisionId> {
        self.check(s)?.snapshot.manifest.items.get(&item).map(|e| e.revision).ok_or(VaultError::NotFound)
    }

    pub fn read(&self, s: &Session, item: ItemId) -> Result<(RevisionId, ItemPayload)> {
        let Snapshot { keys, context, manifest, .. } = &self.check(s)?.snapshot;
        let e = manifest.items.get(&item).ok_or(VaultError::NotFound)?;
        Ok((e.revision, read_item(&self.store, &keys.items, context.identity, item, e)?))
    }

    /// As `read`, for looking through many items: a piece of a file is decrypted only the first time.
    pub fn look(&self, s: &Session, item: ItemId) -> Result<(RevisionId, Stored)> {
        let open = self.check(s)?;
        let now = open.snapshot.manifest.items.get(&item).ok_or(VaultError::NotFound)?.revision;
        // What a panic left behind is only ever a complete entry.
        let known = || open.filed.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((_, filed)) = known().get(&item).filter(|(revision, _)| *revision == now) {
            return Ok((now, Stored::Piece(filed.clone())));
        }
        let (revision, p) = self.read(s, item)?;
        let Some(piece) = p.piece.as_ref().filter(|_| p.kind == ItemKind::File) else { return Ok((revision, Stored::Item(p))) };
        let filed = Arc::new(Filed {
            binder: p.shelf.binder,
            file: piece.file,
            index: piece.index,
            total: piece.total,
            size: piece.data.len() as u64,
            name: Zeroizing::new(p.title.clone()),
        });
        known().insert(item, (revision, filed.clone()));
        Ok((revision, Stored::Piece(filed)))
    }

    /// Gives a lagging checkpoint another chance before anything new is written.
    fn catch_up(&mut self, s: &Session) -> Result<()> {
        self.check(s)?;
        let open = self.open.as_mut().ok_or(VaultError::SessionExpired)?;
        if open.pending {
            open.pending = !Self::advance(&self.store, &mut self.checkpoint, open);
        }
        Ok(())
    }

    /// `base` is the revision being replaced, or `None` for a new item.
    /// Repeating the same request returns the first result.
    pub fn put(&mut self, s: &Session, request: RequestId, item: ItemId, base: Option<RevisionId>, payload: &ItemPayload) -> Result<Saved> {
        self.catch_up(s)?;
        let plain = payload.encode()?;
        let intent = {
            let mut w = cbor::Writer::with_capacity(plain.len() + 64);
            w.array(3).bytes(&item.0).bytes(base.as_ref().map_or(&[], |b| &b.0)).bytes(&plain);
            let encoded: Zeroizing<Vec<u8>> = w.finish();
            intent_digest(&encoded)
        };
        let open = self.check(s)?;
        if let Some(done) = Self::already_done(open, request, &intent)? {
            return Ok(done);
        }
        let Snapshot { keys, context, manifest, .. } = &open.snapshot;
        let old = manifest.items.get(&item);
        if old.map(|e| e.revision) != base {
            return Err(VaultError::RevisionConflict);
        }
        let (mut add, mut drop) = (Vec::new(), Vec::new());
        let key = match old {
            Some(e) => {
                drop.push(e.version_digest);
                let bytes = self.store.object(&e.item_key_digest, ITEM_KEY_MAX)?;
                open_item_key(&keys.items, context.identity, item, e, &bytes)?
            }
            None => {
                let (key, wrapped) = new_item_key(&*self.rng, &keys.items, context.identity, item)?;
                add.push(wrapped);
                key
            }
        };
        let (entry, version) = seal_version(&*self.rng, &key, payload.schema(), &plain)?;
        add.push(version);
        let mut manifest = manifest.clone();
        manifest.items.insert(item, entry);
        Self::remember(&mut manifest, Receipt { request, intent, item, revision: entry.revision });
        let anchored = self.publish(manifest, payload.schema(), add, drop, None)?;
        Ok(Saved { revision: entry.revision, anchored })
    }

    /// Adds many new items in one step: after any interruption either all are there or none.
    pub fn add_all(&mut self, s: &Session, request: RequestId, payloads: &[impl Borrow<ItemPayload>]) -> Result<bool> {
        self.catch_up(s)?;
        let mut plains = Vec::with_capacity(payloads.len());
        let mut w = cbor::Writer::with_capacity(16 + payloads.len() * 40);
        w.array(1).array(payloads.len());
        for p in payloads {
            let plain = p.borrow().encode()?;
            w.bytes(&intent_digest(&plain));
            plains.push(plain);
        }
        let intent = intent_digest(&w.finish());
        let open = self.check(s)?;
        if let Some(done) = Self::already_done(open, request, &intent)? {
            return Ok(done.anchored);
        }
        let Snapshot { keys, context, manifest, .. } = &open.snapshot;
        if manifest.items.len() + payloads.len() > limits::ITEMS {
            return Err(VaultError::ResourceLimit);
        }
        let (mut manifest, mut add) = (manifest.clone(), Vec::with_capacity(payloads.len() * 2 + 1));
        let mut last = None;
        for (payload, plain) in payloads.iter().zip(&plains) {
            let item = ItemId(random(&*self.rng)?);
            let (key, wrapped) = new_item_key(&*self.rng, &keys.items, context.identity, item)?;
            let (entry, version) = seal_version(&*self.rng, &key, payload.borrow().schema(), plain)?;
            add.extend([wrapped, version]);
            manifest.items.insert(item, entry);
            last = Some((item, entry.revision));
        }
        let Some((item, revision)) = last else { return Ok(!open.pending) };
        Self::remember(&mut manifest, Receipt { request, intent, item, revision });
        self.publish(manifest, payloads.iter().map(|p| p.borrow().schema()).max().unwrap_or(0), add, vec![], None)
    }

    /// Removes an item and wipes its stored envelopes. Older backups still contain it.
    /// `base` must be the current revision, so an edit the owner has not seen is never deleted.
    pub fn delete(&mut self, s: &Session, request: RequestId, item: ItemId, base: RevisionId) -> Result<Saved> {
        self.catch_up(s)?;
        let intent = {
            // Two parts where saving has three, so neither can be mistaken for the other.
            let mut w = cbor::Writer::with_capacity(64);
            w.array(2).bytes(&item.0).bytes(&base.0);
            intent_digest(&w.finish())
        };
        let open = self.check(s)?;
        if let Some(done) = Self::already_done(open, request, &intent)? {
            return Ok(done);
        }
        let mut manifest = open.snapshot.manifest.clone();
        let old = manifest.items.remove(&item).ok_or(VaultError::NotFound)?;
        if old.revision != base {
            return Err(VaultError::RevisionConflict);
        }
        Self::remember(&mut manifest, Receipt { request, intent, item, revision: base });
        let anchored = self.publish(manifest, 0, vec![], vec![old.item_key_digest, old.version_digest], None)?;
        Ok(Saved { revision: base, anchored })
    }

    /// Brings in what other devices have changed: all of it in one step, or nothing. Each has the revision that
    /// it replaces, as for `put`, and `None` deletes. It leaves no receipts, since nobody repeats the same request:
    /// whoever calls this looks at the vault again first.
    pub fn bring(&mut self, s: &Session, changes: &[(ItemId, Option<RevisionId>, Option<ItemPayload>)]) -> Result<bool> {
        self.catch_up(s)?;
        let open = self.check(s)?;
        if changes.is_empty() {
            return Ok(!open.pending);
        }
        let Snapshot { keys, context, manifest: before, .. } = &open.snapshot;
        let (mut manifest, mut add, mut drop, mut schema) = (before.clone(), Vec::new(), Vec::new(), 0);
        for (item, base, payload) in changes {
            // Taken from what is left, so an item that is named twice is refused.
            let old = manifest.items.remove(item);
            if old.as_ref().map(|e| e.revision) != *base {
                return Err(VaultError::RevisionConflict);
            }
            let Some(payload) = payload else {
                let old = old.ok_or(VaultError::NotFound)?;
                drop.extend([old.item_key_digest, old.version_digest]);
                continue;
            };
            let key = match &old {
                Some(e) => {
                    drop.push(e.version_digest);
                    open_item_key(&keys.items, context.identity, *item, e, &self.store.object(&e.item_key_digest, ITEM_KEY_MAX)?)?
                }
                None => {
                    let (key, wrapped) = new_item_key(&*self.rng, &keys.items, context.identity, *item)?;
                    add.push(wrapped);
                    key
                }
            };
            let (entry, version) = seal_version(&*self.rng, &key, payload.schema(), &payload.encode()?)?;
            add.push(version);
            schema = schema.max(payload.schema());
            manifest.items.insert(*item, entry);
        }
        if manifest.items.len() > limits::ITEMS {
            return Err(VaultError::ResourceLimit);
        }
        self.publish(manifest, schema, add, drop, None)
    }

    fn sync_key(&self, s: &Session) -> Result<Key<SyncSeal>> {
        let Snapshot { keys, context, .. } = &self.check(s)?.snapshot;
        Ok(keys.manifest.derive(&derive_info(SyncSeal::DERIVE, &context.identity, ROOT_EPOCH, None)))
    }

    /// Seals what is kept beside this vault in order to sync. It opens only while this vault is open, and no
    /// longer once its keys were replaced. `context` says what it is.
    pub fn seal_beside(&self, s: &Session, context: &[u8], plain: &[u8]) -> Result<Sealed> {
        self.sync_key(s)?.seal(&*self.rng, context, plain)
    }

    pub fn open_beside(&self, s: &Session, context: &[u8], sealed: &Sealed) -> Result<Zeroizing<Vec<u8>>> {
        self.sync_key(s)?.open(context, sealed)
    }

    fn already_done(open: &Open, request: RequestId, intent: &[u8; 32]) -> Result<Option<Saved>> {
        match open.snapshot.manifest.receipts.iter().find(|r| r.request == request) {
            None => Ok(None),
            Some(r) if r.intent == *intent => Ok(Some(Saved { revision: r.revision, anchored: !open.pending })),
            Some(_) => Err(VaultError::RequestIdReused),
        }
    }

    fn remember(manifest: &mut Manifest, receipt: Receipt) {
        if manifest.receipts.len() == limits::RECEIPTS {
            manifest.receipts.remove(0);
        }
        manifest.receipts.push(receipt);
    }

    /// Moves to a new manifest: database first, checkpoint second. Returns whether both are done.
    /// `schema` is what the added items need. It goes into the same step as they do, so there is no moment
    /// at which an older program would accept the vault and then meet an item it cannot read.
    fn publish(&mut self, manifest: Manifest, schema: u64, mut add: Vec<Object>, mut drop: Vec<Digest>, bootstrap: Option<Vec<u8>>) -> Result<bool> {
        let open = self.open.as_ref().ok_or(VaultError::SessionExpired)?;
        if open.pending {
            return Err(VaultError::AnchorPending);
        }
        if open.interrupted {
            return Err(VaultError::RotationInterrupted);
        }
        let s = &open.snapshot;
        let next = ManifestContext {
            commit: CommitId(random(&*self.rng)?),
            sequence: s.context.sequence.checked_add(1).ok_or(VaultError::ResourceLimit)?,
            previous: Some(s.head),
            schema: s.context.schema.max(schema),
            ..s.context
        };
        let sealed = seal_manifest(&*self.rng, &s.keys.manifest, next, &manifest)?;
        let (base, head) = (s.head, sealed.digest);
        add.push(sealed);
        let mut ancestors = open.ancestors.clone();
        ancestors.push(base);
        let excess = ancestors.len().saturating_sub(rules::MAX_CATCH_UP);
        drop.extend(ancestors.drain(..excess));
        let change = Change { base, head, add: &add, drop: &drop, bootstrap: bootstrap.as_deref() };
        if let Err(e) = self.store.commit(&change) {
            if e != VaultError::NotCommitted {
                self.lock()?;
            }
            return Err(e);
        }
        let open = self.open.as_mut().ok_or(VaultError::SessionExpired)?;
        (open.snapshot.manifest, open.snapshot.context, open.snapshot.head) = (manifest, next, head);
        open.ancestors = ancestors;
        open.pending = !Self::advance(&self.store, &mut self.checkpoint, open);
        Ok(!open.pending)
    }

    /// The stored bootstrap, confirmed against the open manifest.
    fn bootstrap(&self, open: &Open) -> Result<Bootstrap> {
        let bytes = self.store.bootstrap()?;
        if digest(ObjectKind::Bootstrap, &bytes) != open.snapshot.manifest.bootstrap {
            return Err(VaultError::IntegrityFailure);
        }
        Bootstrap::decode(&bytes)
    }

    /// Whether a recovery code opens this vault now.
    pub fn has_recovery(&self, s: &Session) -> Result<bool> {
        Ok(self.bootstrap(self.check(s)?)?.slots.iter().any(|x| x.context.kind == SlotKind::Recovery))
    }

    /// Makes a recovery code. Asks for a credential again because this adds a second way in.
    /// Nothing is stored until `confirm_recovery`.
    pub fn prepare_recovery(&self, s: &Session, credential: Credential<'_>) -> Result<(NewRecovery, Zeroizing<String>)> {
        let b = self.bootstrap(self.check(s)?)?;
        let root = open_root(&b, credential)?;
        let secret: Key<RecoverySecret> = Key::generate(&*self.rng)?;
        let slot = create::recovery_slot(&*self.rng, b.identity, &root, &secret)?;
        let Session { instance, generation } = self.session();
        Ok((NewRecovery { instance, generation, slot }, secret.to_code()))
    }

    /// Stores the recovery slot only if the code, as it was read back from where the owner keeps it, really opens this vault.
    /// Replaces an earlier code here, but older backups still open with the code they were made with.
    pub fn confirm_recovery(&mut self, s: &Session, new: &NewRecovery, typed: &Key<RecoverySecret>) -> Result<bool> {
        self.catch_up(s)?;
        let open = self.check(s)?;
        if (new.instance, new.generation) != (self.instance, self.generation) {
            return Err(VaultError::SessionExpired);
        }
        let mut b = self.bootstrap(open)?;
        b.slots.retain(|x| x.context.kind != SlotKind::Recovery);
        b.slots.push(RootSlot { context: new.slot.context, root: new.slot.root.clone() });
        b.slots.sort_by_key(|x| x.context.slot);
        let bytes = b.encode();

        // Rehearse from the exact bytes about to be stored, all the way to the current manifest.
        let b = Bootstrap::decode(&bytes)?;
        let keys = root_keys(&open_root(&b, Credential::Recovery(typed))?, &b.identity);
        let head = open.snapshot.head;
        open_manifest(&keys.manifest, &b.identity, &head, &self.store.object(&head, MANIFEST_MAX)?)?;

        let mut manifest = open.snapshot.manifest.clone();
        manifest.bootstrap = digest(ObjectKind::Bootstrap, &bytes);
        self.device = None;
        self.publish(manifest, 0, vec![], vec![], Some(bytes))
    }

    /// Writes a backup and proves it by opening the finished file with `credential` alone.
    pub fn backup(&self, s: &Session, path: &Path, credential: Credential<'_>) -> Result<Report> {
        let Snapshot { context, manifest, head, .. } = &self.check(s)?.snapshot;
        let snapshot = backup::SnapshotRef { context, manifest, head: *head };
        backup::write(&self.store, snapshot, path, credential)
    }
}
