use super::*;

fn hex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}

struct Broken;
impl Entropy for Broken {
    fn fill(&self, _: &mut [u8]) -> Result<()> {
        Err(VaultError::RandomUnavailable)
    }
}

/// draft-irtf-cfrg-xchacha-03, appendix A.3.1
#[test]
fn xchacha20poly1305_known_answer() {
    let key: [u8; 32] = core::array::from_fn(|i| 0x80 + i as u8);
    let nonce: [u8; 24] = core::array::from_fn(|i| 0x40 + i as u8);
    let plain = b"Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.";
    let aad = hex("50515253c0c1c2c3c4c5c6c7");
    let got = XChaCha20Poly1305::new((&key).into()).encrypt((&nonce).into(), Payload { msg: plain, aad: &aad }).unwrap();
    let want = hex("bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b4522f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff921f9664c97637da9768812f615c68b13b52ec0875924c1c7987947deafd8780acf49");
    assert!(got == want);
}

/// RFC 9106, section 5.3
#[test]
fn argon2id_known_answer() {
    let params = argon2::ParamsBuilder::new()
        .m_cost(32).t_cost(3).p_cost(4).output_len(32)
        .data(argon2::AssociatedData::new(&[4; 12]).unwrap())
        .build().unwrap();
    let mut out = [0; 32];
    Argon2::new_with_secret(&[3; 8], Algorithm::Argon2id, Version::V0x13, params).unwrap()
        .hash_password_into(&[1; 32], &[2; 16], &mut out).unwrap();
    assert_eq!(out[..], hex("0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659"));
}

/// RFC 5869, test case 1
#[test]
fn hkdf_known_answer() {
    let mut out = [0; 42];
    hkdf::Hkdf::<Sha256>::new(Some(&hex("000102030405060708090a0b0c")), &[0x0b; 22])
        .expand(&hex("f0f1f2f3f4f5f6f7f8f9"), &mut out).unwrap();
    assert_eq!(out[..], hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"));
}

#[test]
fn any_changed_bit_is_refused() {
    let key: Key<ItemCek> = Key::generate(&OsEntropy).unwrap();
    let sealed = key.seal(&OsEntropy, b"context", b"dummy").unwrap();
    for i in 0..sealed.ciphertext.len() * 8 {
        let mut s = sealed.clone();
        s.ciphertext[i / 8] ^= 1 << (i % 8);
        assert!(key.open(b"context", &s).is_err());
    }
    for i in 0..256 {
        let mut s = sealed.clone();
        s.commitment[i / 8] ^= 1 << (i % 8);
        assert!(key.open(b"context", &s).is_err());
    }
    let mut s = sealed.clone();
    s.nonce[0] ^= 1;
    assert!(key.open(b"context", &s).is_err());
    assert!(key.open(b"other", &sealed).is_err());
    let other: Key<ItemCek> = Key::generate(&OsEntropy).unwrap();
    assert!(other.open(b"context", &sealed).is_err());
}

#[test]
fn repeated_encryption_uses_new_nonces() {
    let key: Key<ItemCek> = Key::generate(&OsEntropy).unwrap();
    let seen: std::collections::HashSet<_> =
        (0..1000).map(|_| key.seal(&OsEntropy, b"", b"same").unwrap().nonce).collect();
    assert_eq!(seen.len(), 1000);
}

#[test]
fn random_failure_stops_the_operation() {
    assert!(matches!(Key::<RootSeed>::generate(&Broken), Err(VaultError::RandomUnavailable)));
    let key: Key<ItemCek> = Key::generate(&OsEntropy).unwrap();
    assert!(matches!(key.seal(&Broken, b"", b"x"), Err(VaultError::RandomUnavailable)));
}

#[test]
fn password_bytes_are_not_normalised_and_are_bounded() {
    let h = |p: &[u8]| hash_password(KdfProfile::Argon2idV1, p, &[7; 16]);
    let same = |a: &[u8], b: &[u8]| *h(a).unwrap().0 == *h(b).unwrap().0;
    assert!(same(b"dummy", b"dummy"));
    assert!(!same(b"dummy", b"dummy "));
    assert!(!same("\u{e9}".as_bytes(), "e\u{301}".as_bytes()));
    assert!(h(b"").is_err());
    assert!(h(&[b'x'; limits::PASSWORD + 1]).is_err());
}
