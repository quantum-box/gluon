//! Backup files: one snapshot, still encrypted, whose every byte is confirmed by the manifest inside.
//!
//! Layout: a sequence of frames, each a 4-byte big-endian length and that many bytes.
//! Header, bootstrap, manifest, then for each item in ID order its key and its current version.
//! The manifest dictates exactly which frames follow, so none can be added, removed or moved.

use crate::create::{Snapshot, build};
use crate::{Session, Vault};
use crate::sealing::*;
use std::fs::File;
use std::io::{BufReader, BufWriter, ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use vault_crypto::*;
use vault_format::*;
use vault_platform::{Checkpoint, CheckpointStore};
use vault_store::{Storage, partial, place};
use vault_types::*;

/// Issued only after every item was decrypted from the file itself.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Report {
    pub vault: VaultId,
    pub commit: CommitId,
    pub head: Digest,
    /// Those that the owner sees in the list, so without the pieces of files.
    pub items: usize,
    /// The way in that was actually tried. Says nothing about the other one.
    pub route: Route,
    pub freshness: Freshness,
}

struct FrameReader {
    file: BufReader<File>,
    left: u64,
}

impl FrameReader {
    fn open(path: &Path) -> Result<Self> {
        let file = File::open(path).map_err(|e| match e.kind() {
            ErrorKind::NotFound => VaultError::NotFound,
            _ => VaultError::Storage,
        })?;
        let meta = file.metadata().map_err(|_| VaultError::Storage)?;
        if !meta.is_file() {
            return Err(VaultError::IntegrityFailure);
        }
        if meta.len() > limits::BACKUP {
            return Err(VaultError::ResourceLimit);
        }
        Ok(Self { file: BufReader::new(file), left: meta.len() })
    }

    /// The claimed length is checked against both the limit and the file before any memory is reserved.
    fn frame(&mut self, max: usize) -> Result<Vec<u8>> {
        let short = |_| VaultError::IntegrityFailure;
        let mut n = [0; 4];
        self.file.read_exact(&mut n).map_err(short)?;
        let n = u32::from_be_bytes(n) as usize;
        self.left = self.left.checked_sub(4 + n as u64).ok_or(VaultError::IntegrityFailure)?;
        if n > max {
            return Err(VaultError::ResourceLimit);
        }
        let mut b = vec![0; n];
        self.file.read_exact(&mut b).map_err(short)?;
        Ok(b)
    }

    fn end(mut self) -> Result<()> {
        let extra = self.file.read(&mut [0]).map_err(|_| VaultError::Storage)?;
        if self.left == 0 && extra == 0 { Ok(()) } else { Err(VaultError::IntegrityFailure) }
    }
}

/// Reads and authenticates a whole backup, handing over each item as it is confirmed.
/// The items count only once this returns `Ok`.
fn read_all(path: &Path, credential: Credential<'_>, known: Option<&Checkpoint>, mut each: impl FnMut(ItemPayload) -> Result<()>) -> Result<Report> {
    let mut r = FrameReader::open(path)?;
    let header = ArchiveHeader::decode(&r.frame(ArchiveHeader::MAX)?)?;
    let bytes = r.frame(limits::BOOTSTRAP)?;
    let b = Bootstrap::decode(&bytes)?;
    if b.identity != header.identity || b.root_epoch != ROOT_EPOCH {
        return Err(VaultError::IntegrityFailure);
    }
    let manifest = r.frame(MANIFEST_MAX)?;
    // Cheap check before the slow password step.
    if digest(ObjectKind::Manifest, &manifest) != header.head {
        return Err(VaultError::IntegrityFailure);
    }
    let keys = root_keys(&open_root(&b, credential)?, &b.identity);
    let s = Snapshot::with_keys(keys, &b.identity, &bytes, header.head, &manifest)?;
    if s.manifest.items.len() as u64 != header.items {
        return Err(VaultError::IntegrityFailure);
    }
    let mut items = 0;
    for (id, e) in &s.manifest.items {
        let key = open_item_key(&s.keys.items, b.identity, *id, e, &r.frame(ITEM_KEY_MAX)?)?;
        let p = open_version(&key, e, &r.frame(limits::ITEM_ENVELOPE)?)?;
        items += usize::from(!p.kind.is_hidden());
        each(p)?;
    }
    r.end()?;
    let freshness = match known {
        None => Freshness::Unknown,
        Some(k) if k.identity == b.identity && k.head == s.head => Freshness::MatchesKnown,
        Some(_) => Freshness::DiffersFromKnown,
    };
    Ok(Report {
        vault: b.identity.vault,
        commit: s.context.commit,
        head: s.head,
        items,
        route: credential.route(),
        freshness,
    })
}

struct Partial {
    path: PathBuf,
    /// Holding it open keeps the name ours.
    _held: File,
    placed: bool,
}
impl Drop for Partial {
    fn drop(&mut self) {
        if !self.placed {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

struct FrameWriter {
    file: BufWriter<File>,
    total: u64,
}
impl FrameWriter {
    fn frame(&mut self, b: &[u8]) -> Result<()> {
        let n = u32::try_from(b.len()).map_err(|_| VaultError::ResourceLimit)?;
        self.total += 4 + u64::from(n);
        if self.total > limits::BACKUP {
            return Err(VaultError::ResourceLimit);
        }
        self.file.write_all(&n.to_be_bytes()).and_then(|()| self.file.write_all(b)).map_err(|_| VaultError::Storage)
    }

    fn finish(self) -> Result<()> {
        self.file.into_inner().map_err(|_| VaultError::Storage)?.sync_all().map_err(|_| VaultError::Storage)
    }
}

fn new_file(path: &Path) -> Result<(FrameWriter, Partial)> {
    if path.try_exists().map_err(|_| VaultError::Storage)? {
        return Err(VaultError::AlreadyExists);
    }
    path.file_name().ok_or(VaultError::Storage)?;
    let (file, name) = partial(path)?;
    let partial = Partial { path: name, _held: file.try_clone().map_err(|_| VaultError::Storage)?, placed: false };
    Ok((FrameWriter { file: BufWriter::new(file), total: 0 }, partial))
}

/// Writes to a temporary name, rereads the file from nothing but `credential`, and only then names it.
pub(crate) fn write(store: &impl Storage, s: SnapshotRef<'_>, path: &Path, credential: Credential<'_>) -> Result<Report> {
    let (mut w, mut partial) = new_file(path)?;
    let id = s.context.identity;
    w.frame(&ArchiveHeader { identity: id, head: s.head, items: s.manifest.items.len() as u64 }.encode())?;
    w.frame(&store.bootstrap()?)?;
    w.frame(&store.object(&s.head, MANIFEST_MAX)?)?;
    for e in s.manifest.items.values() {
        w.frame(&store.object(&e.item_key_digest, ITEM_KEY_MAX)?)?;
        w.frame(&store.object(&e.version_digest, limits::ITEM_ENVELOPE)?)?;
    }
    w.finish()?;

    let known = Checkpoint { identity: id, head: s.head, established: true, next: None };
    let report = read_all(&partial.path, credential, Some(&known), |_| Ok(()))?;
    if report.freshness != Freshness::MatchesKnown {
        return Err(VaultError::IntegrityFailure);
    }
    place(&partial.path, path)?;
    partial.placed = true;
    Ok(report)
}

#[derive(Clone, Copy)]
pub(crate) struct SnapshotRef<'a> {
    pub context: &'a ManifestContext,
    pub manifest: &'a Manifest,
    pub head: Digest,
}

/// Lets a backup use the open vault for one short step at a time. Between two steps the vault can be locked,
/// which ends the backup, and nobody waits for the disk that the backup is on.
pub type Reach<'a, S, C> = dyn FnMut(&mut dyn FnMut(&Vault<S, C>, &Session) -> Result<()>) -> Result<()> + 'a;

impl<S: Storage, C: CheckpointStore> Vault<S, C> {
    /// `RevisionConflict` if something was saved since. The files of then may be gone.
    fn still(&self, s: &Session, head: Digest) -> Result<&Snapshot> {
        let now = &self.check(s)?.snapshot;
        if now.head == head { Ok(now) } else { Err(VaultError::RevisionConflict) }
    }
}

/// Writes a backup of the open vault without asking for its password, and proves it with the keys of this
/// session. The file holds the same locked root key that this session began with, so whatever opened the
/// vault also opens the file. Returns how many items are in it. `IntegrityFailure` is only ever about the open
/// vault, which holds something damaged: another place for the file would not help.
pub fn write_aside<S: Storage, C: CheckpointStore>(path: &Path, reach: &mut Reach<'_, S, C>) -> Result<usize> {
    let (mut w, mut partial) = new_file(path)?;
    let (mut head, mut start, mut entries) = (None, vec![], vec![]);
    let stored = |kind, bytes: Result<Vec<u8>>, want: &Digest| {
        let bytes = bytes.map_err(|e| if e == VaultError::ResourceLimit { VaultError::IntegrityFailure } else { e })?;
        expect_digest(kind, &bytes, want).map(|()| bytes)
    };
    reach(&mut |v, s| {
        let now = &v.check(s)?.snapshot;
        let header = ArchiveHeader { identity: now.context.identity, head: now.head, items: now.manifest.items.len() as u64 };
        start = vec![
            header.encode(),
            stored(ObjectKind::Bootstrap, v.store.bootstrap(), &now.manifest.bootstrap)?,
            stored(ObjectKind::Manifest, v.store.object(&now.head, MANIFEST_MAX), &now.head)?,
        ];
        entries = now.manifest.items.values().copied().collect();
        head = Some(now.head);
        Ok(())
    })?;
    let head = head.ok_or(VaultError::SessionExpired)?;
    for frame in &start {
        w.frame(frame)?;
    }
    for e in &entries {
        let mut frames = vec![];
        reach(&mut |v, s| {
            v.still(s, head)?;
            frames = vec![
                stored(ObjectKind::ItemKey, v.store.object(&e.item_key_digest, ITEM_KEY_MAX), &e.item_key_digest)?,
                stored(ObjectKind::ItemVersion, v.store.object(&e.version_digest, limits::ITEM_ENVELOPE), &e.version_digest)?,
            ];
            Ok(())
        })?;
        for frame in &frames {
            w.frame(frame)?;
        }
    }
    w.finish()?;
    // All that went into the file was whole, so if it is not whole now, the disk it is on is at fault.
    let items = verify_aside(&partial.path, reach).map_err(|e| if e == VaultError::IntegrityFailure { VaultError::Storage } else { e })?;
    place(&partial.path, path)?;
    partial.placed = true;
    Ok(items)
}

/// Reads a whole file and proves that it is the open vault as it is now. `RevisionConflict` if it is not.
pub fn verify_aside<S: Storage, C: CheckpointStore>(path: &Path, reach: &mut Reach<'_, S, C>) -> Result<usize> {
    let mut r = FrameReader::open(path)?;
    let header = ArchiveHeader::decode(&r.frame(ArchiveHeader::MAX)?)?;
    let (bootstrap, manifest) = (r.frame(limits::BOOTSTRAP)?, r.frame(MANIFEST_MAX)?);
    let mut entries = vec![];
    reach(&mut |v, s| {
        let now = v.still(s, header.head)?;
        let (id, all) = (now.context.identity, &now.manifest);
        open_manifest(&now.keys.manifest, &id, &header.head, &manifest)?;
        if header.identity != id || header.items != all.items.len() as u64 || digest(ObjectKind::Bootstrap, &bootstrap) != all.bootstrap {
            return Err(VaultError::IntegrityFailure);
        }
        entries = all.items.iter().map(|(id, e)| (*id, *e)).collect();
        Ok(())
    })?;
    for (item, e) in &entries {
        let (key, version) = (r.frame(ITEM_KEY_MAX)?, r.frame(limits::ITEM_ENVELOPE)?);
        reach(&mut |v, s| {
            let now = v.still(s, header.head)?;
            let key = open_item_key(&now.keys.items, now.context.identity, *item, e, &key)?;
            open_version(&key, e, &version).map(|_| ())
        })?;
    }
    r.end()?;
    Ok(entries.len())
}

/// What a backup says about itself without being opened. Good enough to tell files apart, and no proof.
pub fn backup_header(path: &Path) -> Result<ArchiveHeader> {
    // Looked at first: opening a pipe would never end.
    if !std::fs::symlink_metadata(path).map_err(|_| VaultError::Storage)?.is_file() {
        return Err(VaultError::IntegrityFailure);
    }
    ArchiveHeader::decode(&FrameReader::open(path)?.frame(ArchiveHeader::MAX)?)
}

/// Proves that a backup opens and every item in it can be read. Changes nothing.
pub fn verify_backup(path: &Path, credential: Credential<'_>, known: Option<&Checkpoint>) -> Result<Report> {
    read_all(path, credential, known, |_| Ok(()))
}

/// Makes a new vault with new keys from a backup: all of it or nothing. The backup is only read.
/// The new vault has no recovery code until one is set up.
pub fn restore(
    backup: &Path,
    credential: Credential<'_>,
    known: Option<&Checkpoint>,
    path: &Path,
    checkpoint: &mut impl CheckpointStore,
    new_password: &[u8],
    rng: &dyn Entropy,
) -> Result<Report> {
    let mut report = None;
    build(path, checkpoint, new_password, rng, |seeder| {
        let r = read_all(backup, credential, known, |mut p| {
            // The owner may have narrowed or removed them since. Each one needs a new yes.
            p.rules.clear();
            // New IDs too, so the two vaults cannot be linked by them.
            seeder.add(ItemId(random(rng)?), &p)
        })?;
        report = Some(r);
        Ok(Some(Origin { vault: r.vault, commit: r.commit, head: r.head, freshness: r.freshness }))
    })?;
    report.ok_or(VaultError::IntegrityFailure)
}
