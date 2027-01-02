//! Opening with the owner's own passkey, also after a restart.
//!
//! The passkey is kept outside Gluon, for example in iCloud Keychain. For a salt it gives the same 32 bytes each time (the
//! PRF extension of WebAuthn). Those seal the two working keys in a box that stays on this device. Neither half opens
//! anything alone: with the passkey but without the box there is nothing to open. The root key is never in the box, so a
//! passkey cannot add a way in, replace keys or make a backup. See docs/adr/0016-passkey.md.

use crate::sealing::*;
use crate::{Route, Session, UnlockAttempt, UnlockResult, Vault};
use vault_crypto::*;
use vault_format::*;
use vault_platform::CheckpointStore;
use vault_store::Storage;
use vault_types::*;

/// Permission to make a box, for an owner who has just typed the password.
pub struct NewPasskey {
    generation: u64,
    instance: [u8; 16],
    salt: [u8; 32],
}

impl NewPasskey {
    /// For the passkey, which answers with the secret.
    pub fn salt(&self) -> &[u8; 32] {
        &self.salt
    }
}

/// One that cannot be read opens nothing. It says nothing about the vault.
fn read(kept: &[u8]) -> Result<PasskeyKeys> {
    PasskeyKeys::decode(kept).map_err(|_| VaultError::UnlockFailed)
}

fn kek(secret: &Key<PasskeySecret>, id: &VaultIdentity) -> Key<PasskeyWrap> {
    secret.derive(&derive_info(PasskeyWrap::DERIVE, id, ROOT_EPOCH, None))
}

impl<S: Storage, C: CheckpointStore> Vault<S, C> {
    /// Adds a way in, so it asks for the password again. Slow. Nothing is stored here.
    pub fn prepare_passkey(&self, s: &Session, password: &[u8]) -> Result<NewPasskey> {
        if !self.is_password(s, password)? {
            return Err(VaultError::UnlockFailed);
        }
        Ok(NewPasskey { generation: self.generation, instance: self.instance, salt: random(&*self.rng)? })
    }

    /// The box, for the caller to keep. It is opened once before it is handed out.
    pub fn seal_for_passkey(&self, s: &Session, new: &NewPasskey, credential: &[u8], secret: &Key<PasskeySecret>) -> Result<Vec<u8>> {
        let open = self.check(s)?;
        if (new.instance, new.generation) != (self.instance, self.generation) {
            return Err(VaultError::SessionExpired);
        }
        if credential.is_empty() || credential.len() > PasskeyKeys::CREDENTIAL {
            return Err(VaultError::ResourceLimit);
        }
        let (identity, keys) = (open.snapshot.context.identity, &open.snapshot.keys);
        let kek = kek(secret, &identity);
        let aad = |p| PasskeyKeys::aad(p, &identity, ROOT_EPOCH, credential, &new.salt);
        let sealed = PasskeyKeys {
            identity,
            credential: credential.into(),
            salt: new.salt,
            items: kek.wrap(&*self.rng, &aad(Purpose::PasskeyItemWrap), &keys.items)?,
            manifest: kek.wrap(&*self.rng, &aad(Purpose::PasskeyManifestWrap), &keys.manifest)?,
        };
        let kept = sealed.encode();
        open_box(&read(&kept)?, secret)?;
        Ok(kept)
    }

    /// Which passkey to ask, and for what. `NotFound`: the box is for another vault, or for this one before its keys
    /// were replaced, and will never open anything here again.
    pub fn passkey_wanted(&self, kept: &[u8]) -> Result<(Vec<u8>, [u8; 32])> {
        let kept = read(kept).map_err(|_| VaultError::NotFound)?;
        if Bootstrap::decode(&self.store.bootstrap()?)?.identity != kept.identity {
            return Err(VaultError::NotFound);
        }
        Ok((kept.credential, kept.salt))
    }

    /// Every check of a normal unlock still runs when the result is handed to `finish_unlock`.
    pub fn open_by_passkey(&mut self, kept: &[u8], secret: &Key<PasskeySecret>) -> Result<UnlockResult> {
        let UnlockAttempt { generation, instance, bytes, bootstrap } = self.begin_unlock()?;
        let (kept, identity) = (read(kept)?, bootstrap.identity);
        if kept.identity != identity {
            return Err(VaultError::UnlockFailed);
        }
        let keys = open_box(&kept, secret)?;
        Ok(UnlockResult { generation, instance, bytes, identity, keys, route: Some(Route::Passkey), device: None, hint: None })
    }
}

fn open_box(kept: &PasskeyKeys, secret: &Key<PasskeySecret>) -> Result<RootKeys> {
    let kek = kek(secret, &kept.identity);
    let aad = |p| PasskeyKeys::aad(p, &kept.identity, ROOT_EPOCH, &kept.credential, &kept.salt);
    let failed = |_| VaultError::UnlockFailed;
    Ok(RootKeys {
        items: kek.unwrap_key(&aad(Purpose::PasskeyItemWrap), &kept.items).map_err(failed)?,
        manifest: kek.unwrap_key(&aad(Purpose::PasskeyManifestWrap), &kept.manifest).map_err(failed)?,
    })
}
