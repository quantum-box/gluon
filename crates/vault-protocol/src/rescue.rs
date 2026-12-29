//! Getting the contents out of a vault this device will not accept: its checkpoint is lost, or names
//! another state. Whether it is the latest state can then no longer be known, so it is never
//! accepted as it is. Its items move to a new vault with new keys, which remembers where they came from.

use crate::create::{Snapshot, build};
use crate::sealing::*;
use std::path::Path;
use vault_crypto::*;
use vault_format::*;
use vault_platform::CheckpointStore;
use vault_store::{Salvage, directory};
use vault_types::*;

/// What the owner should see before deciding.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Found {
    /// How many can be read.
    pub items: usize,
    /// Damaged or missing. They must not keep the owner from all the others.
    pub lost: Vec<ItemId>,
    /// How many changes it has seen. An older copy has seen fewer.
    pub sequence: u64,
    pub head: Digest,
}

fn open(refused: &Path, credential: Credential<'_>) -> Result<(Salvage, Snapshot, Found)> {
    // Always beside the refused vault: one left by a crash is cleared by the next attempt, and goes
    // when the owner deletes that folder.
    let salvage = Salvage::of(refused, &directory(refused)?.join("rescue-copy"))?;
    let snapshot = Snapshot::open(salvage.store()?, credential)?;
    let (id, mut lost) = (snapshot.context.identity, Vec::new());
    for (item, e) in &snapshot.manifest.items {
        match read_item(salvage.store()?, &snapshot.keys.items, id, *item, e) {
            Ok(_) => {}
            Err(VaultError::IntegrityFailure | VaultError::NotFound | VaultError::ResourceLimit) => lost.push(*item),
            // Also what a later version wrote. It is not lost, so it must not be left behind as if it were.
            Err(e) => return Err(e),
        }
    }
    let items = snapshot.manifest.items.len() - lost.len();
    if items == 0 && !lost.is_empty() {
        return Err(VaultError::IntegrityFailure);
    }
    let found = Found { items, lost, sequence: snapshot.context.sequence, head: snapshot.head };
    Ok((salvage, snapshot, found))
}

/// Opens a refused vault and tries to read every item in it. Changes nothing.
pub fn examine(refused: &Path, credential: Credential<'_>) -> Result<Found> {
    Ok(open(refused, credential)?.2)
}

/// Moves every readable item into a new vault at `path`, which must not exist yet. All of them or
/// nothing, and only if they are still what `examine` showed the owner. The refused vault stays as it was.
pub fn rescue(
    refused: &Path,
    credential: Credential<'_>,
    shown: Found,
    path: &Path,
    checkpoint: &mut impl CheckpointStore,
    new_password: &[u8],
    rng: &dyn Entropy,
) -> Result<()> {
    let (salvage, old, found) = open(refused, credential)?;
    if found != shown {
        return Err(VaultError::RevisionConflict);
    }
    build(path, checkpoint, new_password, rng, |seeder| {
        let id = old.context.identity;
        for (item, e) in old.manifest.items.iter().filter(|(item, _)| !shown.lost.contains(item)) {
            let mut p = read_item(salvage.store()?, &old.keys.items, id, *item, e)?;
            // Whoever can write to the disk chose which state this is. A rule that the owner has narrowed
            // or removed since must not come back without a new yes.
            p.rules.clear();
            // New IDs too, so the two vaults cannot be linked by them.
            seeder.add(ItemId(random(rng)?), &p)?;
        }
        Ok(Some(Origin { vault: id.vault, commit: old.context.commit, head: old.head, freshness: Freshness::Unknown }))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Vault, create};
    use vault_platform::FileCheckpoint;

    /// Should a later version ever forget to raise the number of the list, this one still leaves nothing behind.
    #[test]
    fn an_item_of_a_later_version_is_not_counted_as_lost() {
        let dir = tempfile::tempdir().unwrap();
        let at = |name: &str| dir.path().join(name);
        let note = |name: &str| FileCheckpoint::new(at(name));
        let by = Credential::Password(b"dummy");
        create(&at("vault"), &mut note("note"), b"dummy", &OsEntropy).unwrap();
        let mut v = Vault::load(&at("vault"), note("note"), Box::new(OsEntropy)).unwrap();
        let s = v.unlock(by).unwrap();
        let known = ItemPayload::new(ItemKind::Note, "known");
        v.put(&s, RequestId([1; 16]), ItemId([1; 16]), None, &known).unwrap();

        let open = v.open.as_ref().unwrap();
        let (keys, context, mut manifest) = (&open.snapshot.keys, open.snapshot.context, open.snapshot.manifest.clone());
        let (key, wrapped) = new_item_key(&OsEntropy, &keys.items, context.identity, ItemId([2; 16])).unwrap();
        let (entry, version) = seal_version(&OsEntropy, &key, 99, &known.encode().unwrap()).unwrap();
        manifest.items.insert(ItemId([2; 16]), entry);
        v.publish(manifest, format::SCHEMA, vec![wrapped, version], vec![], None).unwrap();
        drop(v);

        assert_eq!(examine(&at("vault"), by), Err(VaultError::UnsupportedFormat));
        let shown = Found { items: 1, lost: vec![ItemId([2; 16])], sequence: 2, head: Digest([0; 32]) };
        let moved = rescue(&at("vault"), by, shown, &at("new"), &mut note("new-note"), b"dummy", &OsEntropy);
        assert_eq!(moved, Err(VaultError::UnsupportedFormat));
        assert!(!at("new").exists());
    }
}
