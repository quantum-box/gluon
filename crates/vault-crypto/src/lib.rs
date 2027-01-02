//! Keys, password hashing, key derivation and authenticated encryption.
//! Keys carry their usage as a type and are never printable, cloneable or serialisable.

mod code;
#[cfg(feature = "hybrid")]
pub mod hybrid;
mod secret_key;
mod totp;

pub use secret_key::{SecretKey, SpareKey, SparePass, SpareSeal};
pub use totp::{parse_totp, sha1, totp_code};

use argon2::{Algorithm, Argon2, Block, Params, Version};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305, aead::{Aead, Payload}};
use core::marker::PhantomData;
use hkdf::hmac::{Hmac, Mac};
use sha2::{Digest as _, Sha256};
use vault_format::{KdfProfile, Sealed, cbor::Writer};
use vault_types::{Result, VaultError, format::label, limits};
use zeroize::{Zeroize, Zeroizing};

pub trait Entropy: Send {
    fn fill(&self, out: &mut [u8]) -> Result<()>;
}

/// The operating system generator. Failure stops the operation; there is no fallback.
pub struct OsEntropy;

impl Entropy for OsEntropy {
    fn fill(&self, out: &mut [u8]) -> Result<()> {
        getrandom::fill(out).map_err(|_| VaultError::RandomUnavailable)
    }
}

pub fn random<const N: usize>(rng: &dyn Entropy) -> Result<[u8; N]> {
    let mut b = [0; N];
    rng.fill(&mut b)?;
    Ok(b)
}

pub trait Usage {
    /// Set only for keys obtained by derivation.
    const DERIVE: &'static str = "";
}

macro_rules! usages {
    ($($name:ident $(= $label:literal)?),* $(,)?) => {$(
        pub enum $name {}
        impl Usage for $name { $(const DERIVE: &'static str = $label;)? }
    )*};
}
usages!(
    PasswordOutput,
    PasswordWrap = "password-wrap",
    PasswordCheck = "password-check",
    RecoverySecret,
    RecoveryWrap = "recovery-wrap",
    DeviceSecret,
    DeviceWrap = "device-wrap",
    // What a passkey makes of the salt in its box (the PRF extension of WebAuthn).
    PasskeySecret,
    PasskeyWrap = "passkey-wrap",
    RootSeed,
    ItemWrap = "item-wrap",
    ManifestWrap = "manifest-wrap",
    ItemKek,
    ItemCek,
    ManifestCek,
    // For sync. One key for each list of devices, and what is made from it.
    EpochKey,
    EpochCheck = "epoch-check",
    CommitSeal = "commit-seal",
    ServerAccess,
    PairSecret,
    PairSeal = "pair-seal",
    // For what a device keeps beside its vault in order to sync.
    SyncSeal = "sync-seal",
);

pub struct Key<U: Usage>(Box<[u8; 32]>, PhantomData<U>);

impl<U: Usage> Drop for Key<U> {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

impl<U: Usage> Key<U> {
    pub(crate) fn zero() -> Self {
        Self(Box::new([0; 32]), PhantomData)
    }

    pub fn generate(rng: &dyn Entropy) -> Result<Self> {
        let mut k = Self::zero();
        rng.fill(&mut *k.0)?;
        Ok(k)
    }

    /// Derive a purpose-specific key. `info` comes from `vault_format::derive_info`.
    pub fn derive<D: Usage>(&self, info: &[u8]) -> Key<D> {
        const { assert!(!D::DERIVE.is_empty(), "this key is random, not derived") };
        let mut out = Key::zero();
        hkdf::Hkdf::<Sha256>::new(Some(label::HKDF_SALT), &*self.0)
            .expand(info, &mut *out.0)
            .expect("32 bytes is a valid HKDF length");
        out
    }

    /// Separate keys for encrypting and committing.
    fn split(&self) -> [Zeroizing<[u8; 32]>; 2] {
        let hk = hkdf::Hkdf::<Sha256>::new(Some(label::SEAL_SALT), &*self.0);
        ["encrypt", "commit"].map(|label| {
            let mut k = Zeroizing::new([0; 32]);
            hk.expand(label.as_bytes(), &mut *k).expect("32 bytes is a valid HKDF length");
            k
        })
    }

    pub fn seal(&self, rng: &dyn Entropy, aad: &[u8], plain: &[u8]) -> Result<Sealed> {
        let [encrypt, commit] = self.split();
        let nonce = random(rng)?;
        let ciphertext = XChaCha20Poly1305::new((&*encrypt).into())
            .encrypt((&nonce).into(), Payload { msg: plain, aad })
            .map_err(|_| VaultError::ResourceLimit)?;
        let commitment = commitment(&commit, &nonce, aad, &ciphertext)?.finalize().into_bytes().into();
        Ok(Sealed { nonce, commitment, ciphertext })
    }

    /// Returns nothing at all unless both the commitment and the tag verify.
    pub fn open(&self, aad: &[u8], sealed: &Sealed) -> Result<Zeroizing<Vec<u8>>> {
        let [encrypt, commit] = self.split();
        commitment(&commit, &sealed.nonce, aad, &sealed.ciphertext)?
            .verify_slice(&sealed.commitment)
            .map_err(|_| VaultError::IntegrityFailure)?;
        XChaCha20Poly1305::new((&*encrypt).into())
            .decrypt((&sealed.nonce).into(), Payload { msg: &sealed.ciphertext, aad })
            .map(Zeroizing::new)
            .map_err(|_| VaultError::IntegrityFailure)
    }

    pub fn wrap<W: Usage>(&self, rng: &dyn Entropy, aad: &[u8], key: &Key<W>) -> Result<Sealed> {
        self.seal(rng, aad, &*key.0)
    }

    pub fn unwrap_key<W: Usage>(&self, aad: &[u8], sealed: &Sealed) -> Result<Key<W>> {
        let plain = self.open(aad, sealed)?;
        let mut key = Key::zero();
        if plain.len() != key.0.len() {
            return Err(VaultError::IntegrityFailure);
        }
        key.0.copy_from_slice(&plain);
        Ok(key)
    }
}

/// The few keys whose bytes leave and return. A device secret is guarded by the Secure Enclave between
/// unlocks. An epoch key travels sealed to a device, its check is public, a pair secret is shown as a code, and
/// the password for the server is sent to it.
pub trait Portable: Usage {}
impl Portable for DeviceSecret {}
impl Portable for PasskeySecret {}
impl Portable for EpochKey {}
impl Portable for EpochCheck {}
impl Portable for PairSecret {}
impl Portable for ServerAccess {}

impl<U: Portable> Key<U> {
    /// For handing a secret to whatever guards or carries it.
    pub fn expose(&self) -> Zeroizing<[u8; 32]> {
        Zeroizing::new(*self.0)
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let mut k = Self::zero();
        if bytes.len() != k.0.len() {
            return Err(VaultError::ResourceLimit);
        }
        k.0.copy_from_slice(bytes);
        Ok(k)
    }
}

/// Poly1305 alone lets an attacker craft one ciphertext that opens under many keys, and so test
/// many passwords per attempt (Len, Grubbs, Ristenpart 2021). Hashing key, nonce, context and tag
/// together rules that out, following CTX (Chan, Rogaway 2022).
fn commitment(key: &[u8; 32], nonce: &[u8; 24], aad: &[u8], ciphertext: &[u8]) -> Result<Hmac<Sha256>> {
    let tag = ciphertext.last_chunk::<16>().ok_or(VaultError::IntegrityFailure)?;
    let mut w = Writer::with_capacity(aad.len() + 64);
    w.array(3).bytes(nonce).bytes(tag).bytes(aad);
    let mac = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("HMAC takes any key length");
    Ok(mac.chain_update(&*w.finish()))
}

/// The password's bytes are used exactly as typed: no trimming, no Unicode normalisation.
pub fn hash_password(profile: KdfProfile, password: &[u8], salt: &[u8; 16]) -> Result<Key<PasswordOutput>> {
    if password.is_empty() || password.len() > limits::PASSWORD {
        return Err(VaultError::ResourceLimit);
    }
    let params = match profile {
        KdfProfile::Argon2idV1 => Params::new(65_536, 3, 4, Some(32)),
    }
    .expect("fixed profile is valid");
    let mut memory = vec![Block::default(); params.block_count()];
    let mut out = Key::zero();
    let done = Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into_with_memory(password, salt, &mut *out.0, &mut memory);
    memory.iter_mut().for_each(Zeroize::zeroize);
    done.map_err(|_| VaultError::ResourceLimit)?;
    Ok(out)
}

/// Tells a phone, before it makes its own vault, whether the password typed there is the one of the Mac. It is
/// in the picture that the Mac shows, so somebody may have photographed it. With so few bits, one in 1024 wrong
/// passwords fits, and for whoever guesses, many fit and none is confirmed. A trial, so its first byte is 0.
#[derive(Clone, PartialEq, Eq)]
pub struct PasswordHint([u8; 19]);

impl PasswordHint {
    /// Not a `derive_info`: it is about the password alone, whatever vault it opens.
    const INFO: &[u8] = b"gluon-password-check-0";

    pub fn new(output: &Key<PasswordOutput>, salt: &[u8; 16]) -> Self {
        let check: Key<PasswordCheck> = output.derive(Self::INFO);
        let mut b = [0; 19];
        b[1..17].copy_from_slice(salt);
        b[17..].copy_from_slice(&(u16::from_be_bytes([check.0[0], check.0[1]]) & 0x3ff).to_be_bytes());
        Self(b)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let b: [u8; 19] = bytes.try_into().map_err(|_| VaultError::UnsupportedFormat)?;
        if b[0] != 0 || b[17] > 3 { Err(VaultError::UnsupportedFormat) } else { Ok(Self(b)) }
    }

    pub fn encode(&self) -> [u8; 19] {
        self.0
    }

    /// Slow, by design.
    pub fn fits(&self, password: &[u8]) -> Result<bool> {
        let salt = self.0[1..17].try_into().expect("16 bytes");
        Ok(Self::new(&hash_password(KdfProfile::Argon2idV1, password, &salt)?, &salt) == *self)
    }
}

/// Fingerprint of a requested change. Kept only inside the encrypted manifest,
/// because a bare hash of a short secret can be guessed.
pub fn intent_digest(encoded: &[u8]) -> [u8; 32] {
    Sha256::digest(encoded).into()
}

#[cfg(test)]
mod tests;
