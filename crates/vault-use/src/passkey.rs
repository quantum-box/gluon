//! Creating and using WebAuthn credentials (ES256). The caller must have verified the owner
//! first: every result here states that this happened.
//!
//! Nothing here knows which page asks. The browser checks that the page belongs to the site and puts
//! the page's origin into the hash that is signed. We see only the site and the hash.

use crate::site::is_rp_id;
use p256::ecdsa::{Signature, SigningKey, signature::Signer};
use sha2::{Digest, Sha256};
use vault_crypto::{Entropy, random};
use vault_format::{Passkey, cbor::Writer};
use vault_types::{Result, VaultError, limits};

const ES256: i64 = -7;
/// User present and verified, credential backed up.
const ASSERTED: u8 = 0x1D;
/// The same, and a new credential is attached.
const CREATED: u8 = 0x5D;

/// What a site asks for when it registers a passkey.
pub struct Registration<'a> {
    pub rp_id: &'a str,
    pub user_name: &'a str,
    pub user_handle: &'a [u8],
    /// The site refuses a second passkey beside any of these.
    pub excluded: &'a [Vec<u8>],
    /// COSE algorithm numbers the site accepts.
    pub algorithms: &'a [i64],
}

pub struct Created {
    pub passkey: Passkey,
    pub attestation_object: Vec<u8>,
}

pub struct Assertion {
    pub authenticator_data: Vec<u8>,
    /// DER, as WebAuthn wants it.
    pub signature: Vec<u8>,
}

/// Whether we could make what is asked for, before anybody is bothered with a question.
pub fn check(asked: &Registration<'_>) -> Result<()> {
    if !asked.algorithms.contains(&ES256) {
        return Err(VaultError::UnsupportedFormat);
    }
    if !is_rp_id(asked.rp_id) {
        return Err(VaultError::NotFound);
    }
    if !(1..=limits::USER_HANDLE).contains(&asked.user_handle.len()) || asked.user_name.len() > limits::SHORT_FIELD {
        return Err(VaultError::ResourceLimit);
    }
    Ok(())
}

/// The site excludes this one. One site must not learn of passkeys at another, so only its own count.
pub fn is_excluded(asked: &Registration<'_>, p: &Passkey) -> bool {
    p.rp_id == asked.rp_id && asked.excluded.contains(&p.credential_id)
}

/// `AlreadyExists` if the site excludes a passkey it already has among `existing`.
pub fn create<'a>(
    rng: &dyn Entropy,
    asked: &Registration<'_>,
    existing: impl IntoIterator<Item = &'a Passkey>,
) -> Result<Created> {
    check(asked)?;
    if existing.into_iter().any(|p| is_excluded(asked, p)) {
        return Err(VaultError::AlreadyExists);
    }
    let mut passkey = Passkey {
        rp_id: asked.rp_id.into(),
        credential_id: random::<32>(rng)?.to_vec(),
        user_handle: asked.user_handle.to_vec(),
        user_name: asked.user_name.into(),
        private_key: [0; 32],
    };
    generate(rng, &mut passkey)?;
    let attestation_object = attest(&passkey)?;
    Ok(Created { passkey, attestation_object })
}

/// What a site is told about a passkey when it registers it. The same each time, so that an answer that
/// got lost can be given again.
pub fn attest(passkey: &Passkey) -> Result<Vec<u8>> {
    let key = signing_key(passkey)?;
    let mut data = authenticator_data(&passkey.rp_id, CREATED);
    data.extend([0; 16]); // AAGUID: which product made it is nobody's business
    data.extend((passkey.credential_id.len() as u16).to_be_bytes());
    data.extend(&passkey.credential_id);
    data.extend(cose_key(&key));
    Ok(attestation_object(&data))
}

/// Signs only for exactly the site the passkey was made for.
pub fn sign(passkey: &Passkey, rp_id: &str, client_data_hash: &[u8; 32]) -> Result<Assertion> {
    if passkey.rp_id != rp_id {
        return Err(VaultError::NotFound);
    }
    let authenticator_data = authenticator_data(rp_id, ASSERTED);
    let signature: Signature = signing_key(passkey)?.sign(&[&authenticator_data[..], client_data_hash].concat());
    Ok(Assertion { authenticator_data, signature: signature.to_der().as_bytes().to_vec() })
}

/// Fills in the private key. About one draw in four billion is out of range.
fn generate(rng: &dyn Entropy, passkey: &mut Passkey) -> Result<()> {
    for _ in 0..4 {
        rng.fill(&mut passkey.private_key)?;
        if signing_key(passkey).is_ok() {
            return Ok(());
        }
    }
    Err(VaultError::RandomUnavailable)
}

/// The returned key wipes itself on drop.
fn signing_key(passkey: &Passkey) -> Result<SigningKey> {
    SigningKey::from_slice(&passkey.private_key).map_err(|_| VaultError::IntegrityFailure)
}

/// Site hash, flags and a sign count of 0, which says that no count is kept.
fn authenticator_data(rp_id: &str, flags: u8) -> Vec<u8> {
    let mut data = Sha256::digest(rp_id).to_vec();
    data.extend([flags, 0, 0, 0, 0]);
    data
}

/// {1: 2 (EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}. Written out because our encoder has
/// no negative numbers and only the coordinates vary.
fn cose_key(key: &SigningKey) -> Vec<u8> {
    let point = key.verifying_key().to_encoded_point(false);
    let (x, y) = point.as_bytes()[1..].split_at(32);
    [&[0xA5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20], x, &[0x22, 0x58, 0x20], y].concat()
}

fn attestation_object(authenticator_data: &[u8]) -> Vec<u8> {
    let mut w = Writer::default();
    w.map(3).text("fmt").text("none").text("attStmt").map(0).text("authData").bytes(authenticator_data);
    w.finish_public()
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{ECDSA_P256_SHA256_ASN1, UnparsedPublicKey};
    use std::cell::RefCell;
    use vault_crypto::OsEntropy;

    const HASH: [u8; 32] = [7; 32];

    fn asked<'a>() -> Registration<'a> {
        Registration {
            rp_id: "example.com",
            user_name: "dummy-user",
            user_handle: b"dummy-handle",
            excluded: &[],
            algorithms: &[-257, ES256],
        }
    }

    fn made(asked: &Registration<'_>) -> Created {
        create(&OsEntropy, asked, []).unwrap()
    }

    fn refusal(rng: &dyn Entropy, asked: &Registration<'_>, existing: &[Passkey]) -> Option<VaultError> {
        create(rng, asked, existing).err()
    }

    /// A second reading of CBOR, sharing nothing with the encoder. Demands the shortest lengths.
    #[derive(Clone, PartialEq, Debug)]
    enum Cbor {
        Int(i64),
        Bytes(Vec<u8>),
        Text(String),
        Map(Vec<(Cbor, Cbor)>),
    }

    fn read(b: &mut &[u8]) -> Cbor {
        let mut take = |n: usize| b.split_off(..n).unwrap();
        let first = take(1)[0];
        let n = match first & 31 {
            n @ 0..=23 => usize::from(n),
            size @ 24..=27 => {
                let n = take(1 << (size - 24)).iter().fold(0, |a, b| a << 8 | usize::from(*b));
                assert!(n >= [24, 1 << 8, 1 << 16, 1 << 32][usize::from(size - 24)], "not the shortest length");
                n
            }
            _ => panic!("indefinite length"),
        };
        match first >> 5 {
            0 => Cbor::Int(n as i64),
            1 => Cbor::Int(-1 - n as i64),
            2 => Cbor::Bytes(take(n).to_vec()),
            3 => Cbor::Text(String::from_utf8(take(n).to_vec()).unwrap()),
            5 => Cbor::Map((0..n).map(|_| (read(b), read(b))).collect()),
            t => panic!("unexpected type {t}"),
        }
    }

    fn read_all(mut b: &[u8]) -> Cbor {
        let value = read(&mut b);
        assert!(b.is_empty(), "bytes left over");
        value
    }

    fn attestation(authenticator_data: Vec<u8>) -> Cbor {
        let text = |s: &str| Cbor::Text(s.into());
        Cbor::Map(vec![
            (text("fmt"), text("none")),
            (text("attStmt"), Cbor::Map(vec![])),
            (text("authData"), Cbor::Bytes(authenticator_data)),
        ])
    }

    /// Reads a registration as a site would. Returns the public key as an uncompressed point.
    fn check_registration(c: &Created) -> Vec<u8> {
        let Cbor::Map(outer) = read_all(&c.attestation_object) else { panic!() };
        let Cbor::Bytes(data) = outer[2].1.clone() else { panic!() };
        assert_eq!(Cbor::Map(outer), attestation(data.clone()));

        let site = ring::digest::digest(&ring::digest::SHA256, c.passkey.rp_id.as_bytes());
        assert_eq!(&data[..32], site.as_ref());
        assert_eq!(data[32..37], [0x5D, 0, 0, 0, 0]);
        assert_eq!(data[37..53], [0; 16]);
        assert_eq!(data[53..55], [0, 32]);
        assert!(data[55..87] == c.passkey.credential_id);
        let Cbor::Map(key) = read_all(&data[87..]) else { panic!() };
        let [(k1, kty), (k3, alg), (m1, crv), (m2, Cbor::Bytes(x)), (m3, Cbor::Bytes(y))] = &key[..] else { panic!() };
        assert_eq!([k1, k3, m1, m2, m3], [1, 3, -1, -2, -3].map(Cbor::Int).each_ref());
        assert_eq!([kty, alg, crv], [2, -7, 1].map(Cbor::Int).each_ref());
        assert_eq!((x.len(), y.len()), (32, 32));
        [&[4], &x[..], y].concat()
    }

    fn verifies(point: &[u8], a: &Assertion, hash: &[u8; 32]) -> bool {
        let signed = [&a.authenticator_data[..], hash].concat();
        UnparsedPublicKey::new(&ECDSA_P256_SHA256_ASN1, point).verify(&signed, &a.signature).is_ok()
    }

    #[test]
    fn a_site_accepts_what_it_registered() {
        // Many rounds, because the length of a DER signature depends on its value.
        for round in 0..200u8 {
            let c = made(&asked());
            let point = check_registration(&c);
            let hash = [round; 32];
            let a = sign(&c.passkey, "example.com", &hash).unwrap();
            assert_eq!(a.authenticator_data[..32], *Sha256::digest("example.com"));
            assert_eq!(a.authenticator_data[32..], [0x1D, 0, 0, 0, 0]);
            assert!(verifies(&point, &a, &hash));
            assert!(!verifies(&point, &a, &[round ^ 1; 32]));
        }
    }

    #[test]
    fn a_new_passkey_holds_what_was_asked_and_is_unlike_any_other() {
        let [a, b] = [made(&asked()), made(&asked())].map(|c| c.passkey);
        assert!(a.rp_id == "example.com" && a.user_name == "dummy-user" && a.user_handle == b"dummy-handle");
        assert!(a.private_key != b.private_key && a.credential_id != b.credential_id);
        assert!(a.private_key[..] != a.credential_id[..]);
    }

    #[test]
    fn an_answer_that_got_lost_can_be_given_again() {
        let c = made(&asked());
        assert_eq!(attest(&c.passkey).unwrap(), c.attestation_object);
    }

    #[test]
    fn only_the_exact_site_gets_a_signature() {
        let p = made(&asked()).passkey;
        for other in ["", "www.example.com", "com", "Example.com", "example.com.", "example.com\0", "https://example.com"] {
            assert_eq!(sign(&p, other, &HASH).err(), Some(VaultError::NotFound), "{other:?}");
        }
    }

    #[test]
    fn a_private_key_out_of_range_never_signs() {
        // The order of P-256, from FIPS 186.
        let order: [u8; 32] = [
            0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
            0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84, 0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
        ];
        let mut p = made(&asked()).passkey;
        for bad in [[0; 32], order, [0xFF; 32]] {
            p.private_key = bad;
            assert_eq!(sign(&p, "example.com", &HASH).err(), Some(VaultError::IntegrityFailure));
        }
        p.private_key = order;
        p.private_key[31] -= 1;
        assert!(sign(&p, "example.com", &HASH).is_ok());
    }

    #[test]
    fn an_excluded_passkey_stops_a_second_one_only_at_its_own_site() {
        let first = made(&asked()).passkey;
        let excluded = [vec![1; 32], first.credential_id.clone()];
        let existing = [made(&asked()).passkey, first];
        let again = Registration { excluded: &excluded, ..asked() };
        assert_eq!(refusal(&OsEntropy, &again, &existing), Some(VaultError::AlreadyExists));
        assert_eq!(refusal(&OsEntropy, &again, &existing[..1]), None);
        assert_eq!(refusal(&OsEntropy, &asked(), &existing), None);
        assert_eq!(refusal(&OsEntropy, &Registration { rp_id: "example.net", ..again }, &existing), None);
    }

    #[test]
    fn requests_that_cannot_be_honoured_are_refused() {
        let long_name = "a".repeat(limits::SHORT_FIELD + 1);
        for (bad, why) in [
            (Registration { algorithms: &[-257, -8, 7], ..asked() }, VaultError::UnsupportedFormat),
            (Registration { algorithms: &[], ..asked() }, VaultError::UnsupportedFormat),
            (Registration { rp_id: "", ..asked() }, VaultError::NotFound),
            (Registration { rp_id: "Example.com", ..asked() }, VaultError::NotFound),
            (Registration { rp_id: "https://example.com", ..asked() }, VaultError::NotFound),
            (Registration { rp_id: "127.0.0.1", ..asked() }, VaultError::NotFound),
            (Registration { user_handle: &[], ..asked() }, VaultError::ResourceLimit),
            (Registration { user_handle: &[0; 65], ..asked() }, VaultError::ResourceLimit),
            (Registration { user_name: &long_name, ..asked() }, VaultError::ResourceLimit),
        ] {
            assert_eq!(refusal(&OsEntropy, &bad, &[]), Some(why));
        }
        assert_eq!(refusal(&OsEntropy, &Registration { user_handle: &[0; 64], user_name: "", ..asked() }, &[]), None);
    }

    /// Hands out these fills in order, then fails.
    struct Fixed(RefCell<Vec<u8>>);
    impl Entropy for Fixed {
        fn fill(&self, out: &mut [u8]) -> Result<()> {
            let next = self.0.borrow_mut().pop().ok_or(VaultError::RandomUnavailable)?;
            out.fill(next);
            Ok(())
        }
    }

    #[test]
    fn unusable_randomness_is_drawn_again_but_not_forever() {
        let rng = |fills: &[u8]| Fixed(RefCell::new(fills.iter().rev().copied().collect()));
        let c = create(&rng(&[9, 0xFF, 0, 5]), &asked(), []).unwrap();
        assert!(c.passkey.credential_id == [9; 32] && c.passkey.private_key == [5; 32]);
        check_registration(&c);
        for broken in [&[][..], &[9], &[0; 100]] {
            assert_eq!(refusal(&rng(broken), &asked(), &[]), Some(VaultError::RandomUnavailable));
        }
    }

    #[test]
    fn every_length_is_encoded_as_the_standard_says() {
        for n in (0..=300).chain([65_535, 65_536, 70_000]) {
            let data = vec![n as u8; n];
            assert_eq!(read_all(&attestation_object(&data)), attestation(data));
        }
    }
}
