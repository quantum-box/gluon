//! The keys of a member that is no device, in a box on the server, so that the Secret Key and the master
//! password together let a new device in (docs/adr/0012-start-anywhere.md). No I/O.

use crate::client::hex;
use crate::*;
use vault_crypto::{SecretKey, SparePass, SpareSeal};
use vault_format::{Sealed, cbor::Reader};

/// More than a box ever needs.
const BOX: usize = 4096;

/// To `/v1/box/{place}`, with `pass` as the bearer token.
pub struct SpareRequest {
    pub place: String,
    pub pass: Zeroizing<String>,
    pub what: SpareWhat,
}

pub enum SpareWhat {
    Get,
    /// `fetch` is for the header `x-fetch`: who may get it from now on.
    Put { fetch: String, body: Vec<u8> },
    Delete,
}

/// What a device that manages the others keeps, sealed, to keep the box as it should be.
pub struct Spare {
    secret: SecretKey,
    device: Device,
    seal: Key<SpareSeal>,
    /// Digest of what the server is shown by those who ask for the box.
    fetch: Digest,
    /// Shown to the server to replace the box.
    write: Key<ServerAccess>,
}

/// What the box says about the group.
pub struct Reached {
    pub spare: Spare,
    pub group: Digest,
    /// The newest list when the box was written. The server must have it.
    pub list: Digest,
}

/// What the Secret Key and a password give, whether they are right or not.
pub struct Opening {
    secret: SecretKey,
    seal: Key<SpareSeal>,
    pass: Key<SparePass>,
}

impl Opening {
    /// Slow, by design.
    pub fn new(secret: SecretKey, password: &[u8]) -> Result<Self> {
        let key = secret.with_password(password).map_err(SyncError::Vault)?;
        Ok(Self { secret, seal: key.derive(b"gluon-spare-seal-0"), pass: key.derive(b"gluon-spare-pass-0") })
    }

    pub fn request(&self) -> SpareRequest {
        SpareRequest { place: hex(&self.secret.place()), pass: Zeroizing::new(hex(&*self.pass.expose())), what: SpareWhat::Get }
    }

    pub fn open(self, bytes: &[u8]) -> Result<Reached> {
        let read = || {
            let mut r = Reader::new(bytes, BOX)?;
            let fields = r.map_len(usize::MAX)?;
            if r.f(0)?.u64()? != FORMAT || r.f(1)?.u64()? != SUITE {
                return Err(VaultError::UnsupportedFormat);
            }
            let sealed = Sealed { nonce: r.f(2)?.fixed()?, commitment: r.f(3)?.fixed()?, ciphertext: r.f(4)?.bytes(BOX)?.to_vec() };
            r.end()?;
            if fields != 5 {
                return Err(VaultError::IntegrityFailure);
            }
            let plain = self.seal.open(&context(&self.secret), &sealed)?;
            let mut r = Reader::new(&plain, BOX)?;
            if r.array(4)? != 4 {
                return Err(VaultError::IntegrityFailure);
            }
            let found = (Digest(r.fixed()?), Digest(r.fixed()?), Zeroizing::new(r.bytes(BOX)?.to_vec()), Key::from_bytes(r.bytes(32)?)?);
            r.end()?;
            Ok(found)
        };
        let (group, list, device, write) = read().map_err(refused)?;
        let fetch = Digest(Sha256::digest(*self.pass.expose()).into());
        let spare = Spare { secret: self.secret, device: Device::from_bytes(&device)?, seal: self.seal, fetch, write };
        Ok(Reached { spare, group, list })
    }
}

fn context(secret: &SecretKey) -> Vec<u8> {
    let mut w = Writer::default();
    w.array(4).text("gluon-spare-box").u64(FORMAT).u64(SUITE).bytes(&secret.place());
    w.finish_public()
}

impl Spare {
    /// Slow. The password must be right, or the owner is left with a Secret Key that opens nothing.
    pub fn make(rng: &dyn Entropy, secret: SecretKey, password: &[u8]) -> Result<Self> {
        let Opening { secret, seal, pass } = Opening::new(secret, password)?;
        let fetch = Digest(Sha256::digest(*pass.expose()).into());
        Ok(Self { secret, device: Device::generate(rng)?, seal, fetch, write: Key::generate(rng).map_err(SyncError::Vault)? })
    }

    pub fn secret(&self) -> &SecretKey {
        &self.secret
    }

    /// For the list, with `Role::Spare`.
    pub fn public(&self) -> &PublicKeys {
        self.device.public()
    }

    /// To act as it, and only to add a device.
    pub fn device(&self) -> Result<Device> {
        self.device.again()
    }

    fn request(&self, what: SpareWhat) -> SpareRequest {
        SpareRequest { place: hex(&self.secret.place()), pass: Zeroizing::new(hex(&*self.write.expose())), what }
    }

    pub fn put(&self, rng: &dyn Entropy, group: &Digest, list: &Digest) -> Result<SpareRequest> {
        let mut w = Writer::default();
        w.array(4).bytes(&group.0).bytes(&list.0).bytes(&self.device.expose()).bytes(&*self.write.expose());
        let s = self.seal.seal(rng, &context(&self.secret), &w.finish()).map_err(SyncError::Vault)?;
        let mut w = Writer::default();
        w.map(5).f(0).u64(FORMAT).f(1).u64(SUITE).f(2).bytes(&s.nonce).f(3).bytes(&s.commitment).f(4).bytes(&s.ciphertext);
        Ok(self.request(SpareWhat::Put { fetch: hex(&self.fetch.0), body: w.finish_public() }))
    }

    pub fn delete(&self) -> SpareRequest {
        self.request(SpareWhat::Delete)
    }

    /// It has everything, so it must be sealed.
    pub fn encode(&self) -> Zeroizing<Vec<u8>> {
        let mut w = Writer::default();
        w.array(5).bytes(&*self.secret.expose()).bytes(&self.device.expose()).bytes(&*self.seal.expose());
        w.bytes(&self.fetch.0).bytes(&*self.write.expose());
        w.finish()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let read = || {
            let mut r = Reader::new(bytes, BOX)?;
            if r.array(5)? != 5 {
                return Err(VaultError::IntegrityFailure);
            }
            let (secret, device) = (SecretKey::from_bytes(r.bytes(16)?)?, r.bytes(BOX)?);
            let (seal, fetch, write) = (Key::from_bytes(r.bytes(32)?)?, Digest(r.fixed()?), Key::from_bytes(r.bytes(32)?)?);
            r.end()?;
            Ok((secret, device, seal, fetch, write))
        };
        let (secret, device, seal, fetch, write) = read().map_err(refused)?;
        Ok(Self { secret, device: Device::from_bytes(device)?, seal, fetch, write })
    }
}
