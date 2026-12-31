//! Replacing every key after a leak. The result is a new vault with the old contents,
//! put in place of the old one in a single step. See docs/adr/0003-root-rotation.md.

use crate::create::{Seeder, Snapshot, new_identity, password_slot, recovery_slot};
use crate::sealing::*;
use crate::{Session, Vault};
use vault_crypto::*;
use vault_format::*;
use vault_platform::{Checkpoint, CheckpointStore, Successor};
use vault_store::Storage;
use vault_types::*;
use zeroize::Zeroizing;

/// The way into a vault that does not exist yet. Useless until its recovery code is typed back.
pub struct NewRotation {
    generation: u64,
    instance: [u8; 16],
    /// Holds the only copy of the new root key, locked by the new code.
    slot: RootSlot,
}

impl<S: Storage, C: CheckpointStore> Vault<S, C> {
    /// Makes the new root key and recovery code. Changes nothing: the old code stays valid
    /// until `rotate` reports that it finished.
    pub fn prepare_rotation(&self, s: &Session, credential: Credential<'_>) -> Result<(NewRotation, Zeroizing<String>)> {
        open_root(&self.bootstrap(self.check(s)?)?, credential)?;
        let rng = &*self.rng;
        let (root, secret) = (Key::generate(rng)?, Key::generate(rng)?);
        let slot = recovery_slot(rng, new_identity(rng)?, &root, &secret)?;
        Ok((NewRotation { generation: self.generation, instance: self.instance, slot }, secret.to_code()))
    }

    /// Replaces the vault. Every exit after the announcement leaves it locked.
    ///
    /// `Ok(false)`: the new vault is in place but not yet confirmed. Unlock again at once; until
    /// `status` is no longer `Unconfirmed`, someone could still put the old vault back.
    /// `Indeterminate`: either vault may be in place, so either password may be the valid one.
    pub fn rotate(&mut self, s: &Session, new: NewRotation, typed: &Key<RecoverySecret>, password: &[u8]) -> Result<bool> {
        self.catch_up(s)?;
        let open = self.check(s)?;
        if (new.instance, new.generation) != (self.instance, self.generation) {
            return Err(VaultError::SessionExpired);
        }
        if open.pending {
            return Err(VaultError::AnchorPending);
        }
        let (old, rng) = (&open.snapshot, &*self.rng);
        let slot = new.slot;
        let identity = slot.context.identity;
        let root: Key<RootSeed> =
            recovery_kek(&slot.context, typed).unwrap_key(&slot.context.aad(), &slot.root).map_err(|_| VaultError::CodeMistyped)?;
        // A leaked password would open the new vault just as well.
        match open_root(&self.bootstrap(open)?, Credential::Password(password)) {
            Err(VaultError::UnlockFailed) => {}
            Ok(_) => return Err(VaultError::PasswordReused),
            Err(e) => return Err(e),
        }
        let mut slots = vec![slot, password_slot(rng, identity, &root, password)?];
        slots.sort_by_key(|x| x.context.slot);
        let bootstrap = Bootstrap { identity, root_epoch: ROOT_EPOCH, slots }.encode();

        let mut seeder = Seeder::new(self.store.stage()?, &root, identity, rng);
        drop(root);
        let read_old = |item, e| read_item(&self.store, &old.keys.items, old.context.identity, item, e);
        for (item, e) in &old.manifest.items {
            seeder.add(*item, &read_old(*item, e)?)?;
        }
        let (stage, written, head) = seeder.finish(&bootstrap, old.manifest.origin)?;

        // Rehearse both ways in, then compare every item with the original.
        Snapshot::open(&written, Credential::Recovery(typed))?;
        let copy = Snapshot::open(&written, Credential::Password(password))?;
        if copy.context.identity != identity || copy.head != head || !copy.manifest.items.keys().eq(old.manifest.items.keys()) {
            return Err(VaultError::IntegrityFailure);
        }
        for ((item, new), was) in copy.manifest.items.iter().zip(old.manifest.items.values()) {
            let moved = read_item(&written, &copy.keys.items, identity, *item, new)?;
            if *moved.encode()? != *read_old(*item, was)?.encode()? {
                return Err(VaultError::IntegrityFailure);
            }
        }
        drop((copy, written));

        // From here on no write may slip in between: a save to the old vault would be lost.
        let mut note = Checkpoint { identity: old.context.identity, head: old.head, established: true, next: None };
        let was_interrupted = open.interrupted;
        self.lock()?;
        (self.device, self.hint) = (None, None);
        note.next = Some(Successor { identity, head });
        self.checkpoint.save(&note)?;
        if let Err(e) = self.store.replace(stage) {
            // An earlier warning must outlive a failed retry: only the owner may withdraw it.
            if e == VaultError::NotCommitted && !was_interrupted {
                note.next = None;
                let _ = self.checkpoint.save(&note); // otherwise the next unlock reports it
            }
            return Err(e);
        }
        if self.store.head()? != head {
            return Err(VaultError::Indeterminate);
        }
        Ok(self.checkpoint.save(&Checkpoint { identity, head, established: true, next: None }).is_ok())
    }

    /// Goes back to using the old vault and its old keys. Must be the owner's explicit choice.
    pub fn cancel_rotation(&mut self, s: &Session) -> Result<()> {
        let open = self.check(s)?;
        if !open.interrupted {
            return Ok(());
        }
        let old = &open.snapshot;
        let note = Checkpoint { identity: old.context.identity, head: old.head, established: true, next: None };
        self.checkpoint.save(&note)?;
        if let Some(open) = &mut self.open {
            open.interrupted = false;
        }
        drop(self.store.stage()); // starting a stage removes the abandoned one
        Ok(())
    }
}
