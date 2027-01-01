//! Public-key cryptography for sync and sharing. Every operation needs an old and a new scheme to be broken
//! (docs/adr/0008-sync.md). Both combinations are taken from standards, not made here:
//!
//! - Signatures: MLDSA65-Ed25519-SHA512 of RFC 10073. ML-DSA from AWS-LC, Ed25519 from ring.
//! - Sealing to a device: HPKE (RFC 9180) with MLKEM768-X25519, also called X-Wing, HKDF-SHA256 and
//!   ChaCha20-Poly1305.

use crate::{Entropy, Key, Usage};
use aws_lc_rs::signature::{ML_DSA_65, ML_DSA_65_SIGNING, ParsedPublicKey, PqdsaKeyPair, PqdsaVerifier};
use core::convert::Infallible;
use hpke::rand_core::{TryCryptoRng, TryRng};
use hpke::{Deserializable, Kem, OpModeR, OpModeS, Serializable, aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::XWingRejectNonContrib as XWing};
use ring::signature::{ED25519, Ed25519KeyPair, KeyPair, UnparsedPublicKey};
use sha2::{Digest as _, Sha512};
use vault_types::{Result, VaultError};
use zeroize::{Zeroize, Zeroizing};

const MLDSA_PUBLIC: usize = 1952;
const MLDSA_SIGNATURE: usize = 3309;
pub const VERIFYING_KEY: usize = MLDSA_PUBLIC + 32;
pub const SIGNATURE: usize = MLDSA_SIGNATURE + 64;
pub const DELIVERY_KEY: usize = 1216;
/// What sealing adds in front of the ciphertext, and the tag behind it.
pub const DELIVERY_OVERHEAD: usize = 1120 + 16;

const PREFIX: &[u8] = b"CompositeAlgorithmSignatures2025";
const LABEL: &[u8] = b"COMPSIG-MLDSA65-Ed25519-SHA512";

pub enum MlDsaSeed {}
pub enum Ed25519Seed {}
pub enum DeliverySeed {}
impl Usage for MlDsaSeed {}
impl Usage for Ed25519Seed {}
impl Usage for DeliverySeed {}

/// What both schemes sign: the `M'` of RFC 10073, section 3.2.
fn message(context: &[u8], message: &[u8]) -> Result<Vec<u8>> {
    let length = u8::try_from(context.len()).map_err(|_| VaultError::ResourceLimit)?;
    Ok([PREFIX, LABEL, &[length], context, &Sha512::digest(message)].concat())
}

pub struct SigningKey {
    seeds: (Key<MlDsaSeed>, Key<Ed25519Seed>),
    new: PqdsaKeyPair,
    old: Ed25519KeyPair,
}

impl SigningKey {
    pub fn generate(rng: &dyn Entropy) -> Result<Self> {
        Self::from_seeds(Key::generate(rng)?, Key::generate(rng)?)
    }

    fn from_seeds(new: Key<MlDsaSeed>, old: Key<Ed25519Seed>) -> Result<Self> {
        Ok(Self {
            new: PqdsaKeyPair::from_seed(&ML_DSA_65_SIGNING, &*new.0).map_err(|_| VaultError::IntegrityFailure)?,
            old: Ed25519KeyPair::from_seed_unchecked(&*old.0).map_err(|_| VaultError::IntegrityFailure)?,
            seeds: (new, old),
        })
    }

    /// For keeping it, encrypted, on the device it was made on.
    pub fn expose(&self) -> Zeroizing<Vec<u8>> {
        Zeroizing::new([&self.seeds.0.0[..], &self.seeds.1.0[..]].concat())
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let (new, old) = bytes.split_at_checked(32).ok_or(VaultError::IntegrityFailure)?;
        Self::from_seeds(key(new)?, key(old)?)
    }

    pub fn public(&self) -> VerifyingKey {
        let mut out = [0; VERIFYING_KEY];
        let (new, old) = out.split_at_mut(MLDSA_PUBLIC);
        new.copy_from_slice(aws_lc_rs::signature::KeyPair::public_key(&self.new).as_ref());
        old.copy_from_slice(self.old.public_key().as_ref());
        VerifyingKey(Box::new(out))
    }

    /// `context` tells one kind of signed message from another.
    pub fn sign(&self, context: &[u8], m: &[u8]) -> Result<Vec<u8>> {
        let m = message(context, m)?;
        let mut out = vec![0; MLDSA_SIGNATURE];
        self.new.sign_with_context(&m, LABEL, &mut out).map_err(|_| VaultError::RandomUnavailable)?;
        out.extend_from_slice(self.old.sign(&m).as_ref());
        Ok(out)
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct VerifyingKey(Box<[u8; VERIFYING_KEY]>);

impl VerifyingKey {
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        Ok(Self(Box::new(bytes.try_into().map_err(|_| VaultError::IntegrityFailure)?)))
    }
    pub fn as_bytes(&self) -> &[u8] {
        &*self.0
    }

    /// Both signatures must hold. There is no way to ask for one of them.
    pub fn verify(&self, context: &[u8], m: &[u8], signature: &[u8]) -> Result<()> {
        if signature.len() != SIGNATURE {
            return Err(VaultError::IntegrityFailure);
        }
        let m = message(context, m)?;
        let (new, old) = signature.split_at(MLDSA_SIGNATURE);
        let (new_key, old_key) = self.0.split_at(MLDSA_PUBLIC);
        let failed = |_| VaultError::IntegrityFailure;
        let parsed = ParsedPublicKey::new(&ML_DSA_65, new_key).map_err(failed)?;
        PqdsaVerifier::new(&parsed).map_err(failed)?.verify_with_context(&m, LABEL, new).map_err(|_| VaultError::IntegrityFailure)?;
        UnparsedPublicKey::new(&ED25519, old_key).verify(&m, old).map_err(|_| VaultError::IntegrityFailure)
    }
}

/// Opens what was sealed to one device.
pub struct OpeningKey(Key<DeliverySeed>);

impl OpeningKey {
    pub fn generate(rng: &dyn Entropy) -> Result<Self> {
        Key::generate(rng).map(Self)
    }
    pub fn expose(&self) -> Zeroizing<[u8; 32]> {
        Zeroizing::new(*self.0.0)
    }
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        key(bytes).map(Self)
    }

    fn secret(&self) -> Result<<XWing as Kem>::PrivateKey> {
        Deserializable::from_bytes(&*self.0.0).map_err(|_| VaultError::IntegrityFailure)
    }

    pub fn public(&self) -> Result<DeliveryKey> {
        DeliveryKey::from_bytes(&XWing::sk_to_pk(&self.secret()?).to_bytes())
    }

    /// `info` must be what it was sealed under. Says nothing about who sealed it.
    pub fn open(&self, info: &[u8], sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        let bad = |_| VaultError::IntegrityFailure;
        let (enc, ciphertext) = sealed.split_at_checked(DELIVERY_OVERHEAD - 16).ok_or(VaultError::IntegrityFailure)?;
        let enc = Deserializable::from_bytes(enc).map_err(bad)?;
        hpke::single_shot_open::<ChaCha20Poly1305, HkdfSha256, XWing>(&OpModeR::Base, &self.secret()?, &enc, info, ciphertext, b"")
            .map(Zeroizing::new)
            .map_err(bad)
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct DeliveryKey(Box<[u8; DELIVERY_KEY]>);

impl DeliveryKey {
    /// Refuses a key that nothing can be sealed to, before it gets into a list of devices.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        <XWing as Kem>::PublicKey::from_bytes(bytes).map_err(|_| VaultError::IntegrityFailure)?;
        Ok(Self(Box::new(bytes.try_into().map_err(|_| VaultError::IntegrityFailure)?)))
    }
    pub fn as_bytes(&self) -> &[u8] {
        &*self.0
    }

    pub fn seal(&self, rng: &dyn Entropy, info: &[u8], plain: &[u8]) -> Result<Vec<u8>> {
        let to = Deserializable::from_bytes(&*self.0).map_err(|_| VaultError::IntegrityFailure)?;
        // Drawn first, so that a failing generator stops here and is never papered over.
        let mut drawn = Drawn { bytes: [0; 64], used: 0 };
        rng.fill(&mut drawn.bytes)?;
        let (enc, ciphertext) = hpke::single_shot_seal_with_rng::<ChaCha20Poly1305, HkdfSha256, XWing>(&OpModeS::Base, &to, info, plain, b"", &mut drawn)
            .map_err(|_| VaultError::IntegrityFailure)?;
        Ok([&enc.to_bytes()[..], &ciphertext].concat())
    }
}

/// Exactly the 64 random bytes that one encapsulation takes.
struct Drawn {
    bytes: [u8; 64],
    used: usize,
}

impl TryRng for Drawn {
    type Error = Infallible;
    fn try_next_u32(&mut self) -> Result<u32, Infallible> {
        let mut b = [0; 4];
        self.try_fill_bytes(&mut b)?;
        Ok(u32::from_le_bytes(b))
    }
    fn try_next_u64(&mut self) -> Result<u64, Infallible> {
        let mut b = [0; 8];
        self.try_fill_bytes(&mut b)?;
        Ok(u64::from_le_bytes(b))
    }
    fn try_fill_bytes(&mut self, out: &mut [u8]) -> Result<(), Infallible> {
        let end = self.used + out.len();
        out.copy_from_slice(self.bytes.get(self.used..end).expect("X-Wing takes 64 random bytes"));
        self.used = end;
        Ok(())
    }
}
impl TryCryptoRng for Drawn {}
impl Drop for Drawn {
    fn drop(&mut self) {
        self.bytes.zeroize();
    }
}

fn key<U: Usage>(bytes: &[u8]) -> Result<Key<U>> {
    let mut k = Key::zero();
    if bytes.len() != k.0.len() {
        return Err(VaultError::IntegrityFailure);
    }
    k.0.copy_from_slice(bytes);
    Ok(k)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::OsEntropy;

    fn broken(mut b: Vec<u8>, at: usize) -> Vec<u8> {
        b[at] ^= 1;
        b
    }

    #[test]
    fn a_signature_needs_both_schemes() {
        let (key, other) = (SigningKey::generate(&OsEntropy).unwrap(), SigningKey::generate(&OsEntropy).unwrap());
        let s = key.sign(b"kind", b"hello").unwrap();
        let public = key.public();
        assert_eq!(public.verify(b"kind", b"hello", &s), Ok(()));
        for (context, m) in [(&b"kind"[..], &b"hallo"[..]), (b"king", b"hello"), (b"kin", b"dhello")] {
            assert!(public.verify(context, m, &s).is_err());
        }
        assert!(other.public().verify(b"kind", b"hello", &s).is_err());
        // Whoever breaks one scheme can make that half, but not the other.
        let o = other.sign(b"kind", b"hello").unwrap();
        for forged in [
            [&s[..MLDSA_SIGNATURE], &o[MLDSA_SIGNATURE..]].concat(),
            [&o[..MLDSA_SIGNATURE], &s[MLDSA_SIGNATURE..]].concat(),
            broken(s.clone(), 0),
            broken(s.clone(), SIGNATURE - 1),
            s[..MLDSA_SIGNATURE].to_vec(),
            s[MLDSA_SIGNATURE..].to_vec(),
            vec![],
        ] {
            assert!(public.verify(b"kind", b"hello", &forged).is_err());
        }
    }

    /// RFC 10073 as read by another implementation of both schemes, from the bytes alone.
    #[test]
    fn another_implementation_agrees_on_signatures() {
        use ed25519_dalek::Verifier as _;
        let key = SigningKey::generate(&OsEntropy).unwrap();
        let (s, public) = (key.sign(b"ctx", b"text").unwrap(), key.public());
        let mut m = b"CompositeAlgorithmSignatures2025COMPSIG-MLDSA65-Ed25519-SHA512\x03ctx".to_vec();
        m.extend(Sha512::digest(b"text"));
        let new = ml_dsa::VerifyingKey::<ml_dsa::MlDsa65>::decode(public.as_bytes()[..1952].try_into().unwrap());
        let signature = ml_dsa::Signature::decode(s[..3309].try_into().unwrap()).unwrap();
        assert!(new.verify_with_context(&m, b"COMPSIG-MLDSA65-Ed25519-SHA512", &signature));
        assert!(!new.verify_with_context(&m, b"", &signature));
        let old = ed25519_dalek::VerifyingKey::from_bytes(public.as_bytes()[1952..].try_into().unwrap()).unwrap();
        old.verify(&m, &ed25519_dalek::Signature::from_slice(&s[3309..]).unwrap()).unwrap();
    }

    /// The official vectors, made by the authors of RFC 10073 with their own program.
    #[test]
    fn the_vectors_of_rfc_10073_hold() {
        let all = include_str!("../../../vectors/rfc10073.txt");
        let get = |name: &str| -> Vec<u8> {
            let lines = all.lines().skip_while(|l| *l != name).skip(1).take_while(|l| !l.is_empty());
            let hex: String = lines.collect();
            assert!(!hex.is_empty(), "{name}");
            (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
        };
        let (m, ctx, key) = (get("m"), get("ctx"), SigningKey::from_bytes(&get("sk")).unwrap());
        assert!(key.public().as_bytes() == get("pk"), "the same key comes of the same seeds");
        let public = VerifyingKey::from_bytes(&get("pk")).unwrap();
        let all = [(&b""[..], get("s")), (&ctx, get("sWithContext"))];
        for (context, s) in &all {
            assert_eq!(public.verify(context, &m, s), Ok(()));
            for at in [0, MLDSA_SIGNATURE - 1, MLDSA_SIGNATURE, SIGNATURE - 1] {
                assert!(public.verify(context, &m, &broken(s.clone(), at)).is_err(), "byte {at}");
            }
            assert!(public.verify(context, &m[1..], s).is_err());
            // ML-DSA draws something new for each signature. Ed25519 does not, so this half must be the same.
            let ours = key.sign(context, &m).unwrap();
            assert!(ours[MLDSA_SIGNATURE..] == s[MLDSA_SIGNATURE..]);
            assert_eq!(public.verify(context, &m, &ours), Ok(()));
        }
        assert!(public.verify(b"", &m, &all[1].1).is_err() && public.verify(&ctx, &m, &all[0].1).is_err());
    }

    #[test]
    fn keys_come_back_from_their_bytes() {
        let sign = SigningKey::generate(&OsEntropy).unwrap();
        assert!(SigningKey::from_bytes(&sign.expose()).unwrap().public() == sign.public());
        let open = OpeningKey::generate(&OsEntropy).unwrap();
        assert!(OpeningKey::from_bytes(&*open.expose()).unwrap().public().unwrap() == open.public().unwrap());
        assert!(SigningKey::from_bytes(&[0; 63]).is_err() && OpeningKey::from_bytes(&[0; 31]).is_err());
    }

    #[test]
    fn only_the_addressee_opens_and_only_in_context() {
        let (key, other) = (OpeningKey::generate(&OsEntropy).unwrap(), OpeningKey::generate(&OsEntropy).unwrap());
        let sealed = key.public().unwrap().seal(&OsEntropy, b"info", b"secret").unwrap();
        assert_eq!(sealed.len(), DELIVERY_OVERHEAD + 6);
        assert_eq!(&**key.open(b"info", &sealed).unwrap(), b"secret");
        assert!(other.open(b"info", &sealed).is_err() && key.open(b"inf0", &sealed).is_err());
        // The first bytes belong to ML-KEM, the last 32 before the ciphertext to X25519.
        for at in [0, 1087, 1088, 1119, 1120, sealed.len() - 1] {
            assert!(key.open(b"info", &broken(sealed.clone(), at)).is_err(), "byte {at}");
        }
        assert!(key.open(b"info", &sealed[..1119]).is_err());
    }

    /// Someone who breaks one scheme learns that scheme's shared secret. The other still keeps them out.
    #[test]
    fn replacing_either_half_of_the_encapsulation_changes_the_key() {
        let key = OpeningKey::generate(&OsEntropy).unwrap();
        let to = key.public().unwrap();
        let (a, b) = (to.seal(&OsEntropy, b"", b"one").unwrap(), to.seal(&OsEntropy, b"", b"two").unwrap());
        assert!(key.open(b"", &[&a[..1088], &b[1088..1120], &a[1120..]].concat()).is_err());
        assert!(key.open(b"", &[&b[..1088], &a[1088..]].concat()).is_err());
    }

    #[test]
    fn a_failing_generator_stops_everything() {
        struct Broken;
        impl Entropy for Broken {
            fn fill(&self, _: &mut [u8]) -> Result<()> {
                Err(VaultError::RandomUnavailable)
            }
        }
        assert!(SigningKey::generate(&Broken).is_err() && OpeningKey::generate(&Broken).is_err());
        let to = OpeningKey::generate(&OsEntropy).unwrap().public().unwrap();
        assert_eq!(to.seal(&Broken, b"", b"x").err(), Some(VaultError::RandomUnavailable));
    }
}
