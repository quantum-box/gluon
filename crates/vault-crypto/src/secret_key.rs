//! Together with the master password, the Secret Key lets a new device in without another one at hand
//! (docs/adr/0012-start-anywhere.md). The server never sees it. Without it, nothing that the server holds
//! can be used to try passwords.

use crate::{Entropy, Key, PasswordOutput, Portable, Usage, code, hash_password};
use hkdf::Hkdf;
use sha2::Sha256;
use vault_format::KdfProfile;
use vault_types::{Result, VaultError, format::label};
use zeroize::Zeroizing;

/// In front of the code, so that it is not mistaken for a recovery code. The 0 is for a trial.
const PREFIX: &str = "GSK0";
/// 16 secret bytes and 4 check bytes.
const RAW: usize = 20;
const CHARS: usize = 32;

/// 128 random bits.
pub struct SecretKey(Zeroizing<[u8; 16]>);

pub enum SpareKey {}
impl Usage for SpareKey {}
/// Seals the box on the server.
pub enum SpareSeal {}
impl Usage for SpareSeal {
    const DERIVE: &'static str = "spare-seal";
}
impl Portable for SpareSeal {}
/// Shown to the server to be given the box.
pub enum SparePass {}
impl Usage for SparePass {
    const DERIVE: &'static str = "spare-pass";
}
impl Portable for SparePass {}

impl SecretKey {
    pub fn generate(rng: &dyn Entropy) -> Result<Self> {
        let mut k = Zeroizing::new([0; 16]);
        rng.fill(&mut *k)?;
        Ok(Self(k))
    }

    /// For keeping it on a device that manages the others, sealed.
    pub fn expose(&self) -> Zeroizing<[u8; 16]> {
        self.0.clone()
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        Ok(Self(Zeroizing::new(bytes.try_into().map_err(|_| VaultError::IntegrityFailure)?)))
    }

    pub fn to_code(&self) -> Zeroizing<String> {
        let mut raw = Zeroizing::new([0; RAW]);
        raw[..16].copy_from_slice(&*self.0);
        raw[16..].copy_from_slice(&code::check(b"gluon-secret-key-0", &*self.0));
        code::write::<CHARS>(PREFIX, &*raw)
    }

    pub fn from_code(typed: &str) -> Result<Self> {
        let raw = code::read::<RAW, CHARS>(PREFIX, typed)?;
        if raw[16..] != code::check(b"gluon-secret-key-0", &raw[..16]) {
            return Err(VaultError::CodeMistyped);
        }
        Self::from_bytes(&raw[..16])
    }

    fn part<const N: usize>(&self, info: &[u8]) -> Zeroizing<[u8; N]> {
        let mut out = Zeroizing::new([0; N]);
        Hkdf::<Sha256>::new(Some(label::HKDF_SALT), &*self.0).expand(info, &mut *out).expect("short enough");
        out
    }

    /// What the box is called on the server. Only who has this key can ask for it.
    pub fn place(&self) -> [u8; 32] {
        *self.part(b"gluon-spare-place-0")
    }

    /// Slow. The salt comes from this key and the settings are fixed, so the server has no say in either.
    pub fn with_password(&self, password: &[u8]) -> Result<Key<SpareKey>> {
        let output: Key<PasswordOutput> = hash_password(KdfProfile::Argon2idV1, password, &*self.part(b"gluon-spare-salt-0"))?;
        let mut both = Zeroizing::new([0; 64]);
        both[..32].copy_from_slice(&*self.part::<32>(b"gluon-spare-half-0"));
        both[32..].copy_from_slice(&*output.0);
        let mut key = Key::zero();
        Hkdf::<Sha256>::new(Some(label::HKDF_SALT), &*both).expand(b"gluon-spare-key-0", &mut *key.0).expect("32 bytes");
        Ok(key)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{OsEntropy, RecoverySecret};

    #[test]
    fn a_secret_key_survives_being_typed_and_catches_mistakes() {
        for _ in 0..50 {
            let key = SecretKey::generate(&OsEntropy).unwrap();
            let code = key.to_code();
            assert_eq!(code.len(), 4 + 32 + 7);
            assert_eq!(*SecretKey::from_code(&code.to_lowercase().replace('-', " ").replace('0', "o")).unwrap().0, *key.0);
            for i in (0..code.len()).filter(|i| code.as_bytes()[*i] != b'-') {
                let mut wrong = code.as_bytes().to_vec();
                wrong[i] = if wrong[i] == b'7' { b'8' } else { b'7' };
                assert!(SecretKey::from_code(std::str::from_utf8(&wrong).unwrap()).is_err());
            }
        }
        // Neither code passes for the other.
        let recovery: Key<RecoverySecret> = Key::generate(&OsEntropy).unwrap();
        assert!(SecretKey::from_code(&recovery.to_code()).is_err());
        assert!(Key::<RecoverySecret>::from_code(&SecretKey::generate(&OsEntropy).unwrap().to_code()).is_err());
    }

    #[test]
    fn both_halves_count() {
        let [a, b] = [[1; 16], [2; 16]].map(|k| SecretKey::from_bytes(&k).unwrap());
        let seal = |k: &SecretKey, p: &[u8]| *k.with_password(p).unwrap().derive::<SpareSeal>(b"x").expose();
        assert_eq!(seal(&a, b"dummy"), seal(&a, b"dummy"));
        assert_ne!(seal(&a, b"dummy"), seal(&a, b"dummx"));
        assert_ne!(seal(&a, b"dummy"), seal(&b, b"dummy"));
        assert_ne!(a.place(), b.place());
        assert_ne!(a.place()[..16], *a.part::<16>(b"gluon-spare-salt-0"));
    }
}
