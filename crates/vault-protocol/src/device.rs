//! Opening again without the password.
//!
//! After a password unlock the two working keys are sealed under a random device secret. The box
//! stays here, in memory, unless the caller takes a copy to keep; the secret goes to the caller, which must
//! guard it with hardware.
//! Neither half opens anything alone. The root key itself is never in the box, so a device unlock
//! cannot add a way in, replace keys or make a backup: those ask for a real credential.

use crate::sealing::*;
use vault_crypto::*;
use vault_format::*;
use vault_types::*;

pub(crate) struct DeviceBox(DeviceKeys);

fn kek(secret: &Key<DeviceSecret>, id: &VaultIdentity) -> Key<DeviceWrap> {
    secret.derive(&derive_info(DeviceWrap::DERIVE, id, ROOT_EPOCH, None))
}

impl DeviceBox {
    pub fn seal(rng: &dyn Entropy, identity: VaultIdentity, keys: &RootKeys) -> Result<(Self, Key<DeviceSecret>)> {
        let secret = Key::generate(rng)?;
        let kek = kek(&secret, &identity);
        let aad = |p| device_aad(p, &identity, ROOT_EPOCH);
        let items = kek.wrap(rng, &aad(Purpose::DeviceItemWrap), &keys.items)?;
        let manifest = kek.wrap(rng, &aad(Purpose::DeviceManifestWrap), &keys.manifest)?;
        Ok((Self(DeviceKeys { identity, items, manifest }), secret))
    }

    pub fn encode(&self) -> Vec<u8> {
        self.0.encode()
    }

    /// One that cannot be read opens nothing, like one for another vault. It says nothing about the vault.
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        DeviceKeys::decode(bytes).map(Self).map_err(|_| VaultError::UnlockFailed)
    }

    pub fn open(&self, identity: &VaultIdentity, secret: &Key<DeviceSecret>) -> Result<RootKeys> {
        if self.0.identity != *identity {
            return Err(VaultError::UnlockFailed);
        }
        let kek = kek(secret, identity);
        let aad = |p| device_aad(p, identity, ROOT_EPOCH);
        let failed = |_| VaultError::UnlockFailed;
        Ok(RootKeys {
            items: kek.unwrap_key(&aad(Purpose::DeviceItemWrap), &self.0.items).map_err(failed)?,
            manifest: kek.unwrap_key(&aad(Purpose::DeviceManifestWrap), &self.0.manifest).map_err(failed)?,
        })
    }
}
