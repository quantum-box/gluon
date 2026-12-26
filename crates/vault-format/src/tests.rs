use super::*;
use crate::cbor::Reader;

fn read_uint(b: &[u8]) -> Result<u64> {
    let mut r = Reader::new(b, 64)?;
    let n = r.u64()?;
    r.end()?;
    Ok(n)
}

#[test]
fn integers_have_one_encoding() {
    for n in [0, 23, 24, 255, 256, 65_535, 65_536, u64::from(u32::MAX), u64::from(u32::MAX) + 1, u64::MAX] {
        let mut w = Writer::default();
        w.u64(n);
        assert_eq!(read_uint(&w.finish()), Ok(n));
    }
    let long: [&[u8]; 4] = [&[0x18, 23], &[0x19, 0, 255], &[0x1a, 0, 0, 255, 255], &[0x1b, 0, 0, 0, 0, 255, 255, 255, 255]];
    for b in long {
        assert_eq!(read_uint(b), Err(VaultError::IntegrityFailure));
    }
}

#[test]
fn trailing_truncated_and_indefinite_input_is_rejected() {
    for b in [&[0x01, 0x00][..], &[0x19, 1], &[], &[0x1f], &[0xf9, 0, 0], &[0xc0, 1]] {
        assert_eq!(read_uint(b), Err(VaultError::IntegrityFailure));
    }
    assert!(Reader::new(&[0x5f, 0xff], 64).unwrap().bytes(8).is_err());
    assert!(Reader::new(&[0x62, 0xff, 0xff], 64).unwrap().text(8).is_err());
}

#[test]
fn duplicate_reordered_and_unknown_keys_are_rejected() {
    for keys in [[0u64, 0], [1, 0], [0, 2]] {
        let mut w = Writer::default();
        w.map(2).f(keys[0]).u64(1).f(keys[1]).u64(1);
        let b = w.finish();
        let mut r = Reader::new(&b, 64).unwrap();
        r.map(2).unwrap();
        let ok = (|| -> Result<()> {
            r.f(0)?.u64()?;
            r.f(1)?.u64()?;
            Ok(())
        })();
        assert!(ok.is_err());
    }
}

#[test]
fn declared_length_is_checked_before_allocation() {
    let huge = [0x5b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff];
    assert_eq!(Reader::new(&huge, 64).unwrap().bytes(32), Err(VaultError::ResourceLimit));
    assert!(matches!(Bootstrap::decode(&vec![0; limits::BOOTSTRAP + 1]), Err(VaultError::ResourceLimit)));
}

const PASSWORD: SlotKind = SlotKind::Password { kdf: KdfProfile::Argon2idV1, salt: [4; 16] };

fn bootstrap(ids: &[(u8, SlotKind)]) -> Bootstrap {
    let identity = VaultIdentity { owner: OwnerId([1; 16]), vault: VaultId([2; 16]) };
    let slot = |(id, kind)| RootSlot {
        context: SlotContext { identity, root_epoch: 1, slot: SlotId([id; 16]), kind },
        root: Sealed { nonce: [5; 24], commitment: [7; 32], ciphertext: vec![6; 48] },
    };
    Bootstrap { identity, root_epoch: 1, slots: ids.iter().map(|i| slot(*i)).collect() }
}

#[test]
fn bootstrap_roundtrips_and_rejects_bad_catalogues() {
    let r = SlotKind::Recovery;
    let good = bootstrap(&[(3, PASSWORD), (4, r)]).encode();
    assert_eq!(Bootstrap::decode(&good).unwrap().encode(), good);
    let p = PASSWORD;
    // repeated ID, wrong order, none, no password, two passwords, two recovery slots
    for ids in [&[(3, p), (3, r)][..], &[(4, p), (3, r)], &[], &[(3, r)], &[(3, p), (4, p)], &[(3, p), (4, r), (5, r)]] {
        assert!(Bootstrap::decode(&bootstrap(ids).encode()).is_err());
    }
    // Any single changed bit is either refused or yields different canonical bytes, never the same meaning.
    for i in 0..good.len() * 8 {
        let mut b = good.clone();
        b[i / 8] ^= 1 << (i % 8);
        if let Ok(x) = Bootstrap::decode(&b) {
            assert_eq!(x.encode(), b);
        }
    }
}

#[test]
fn unknown_suite_and_kdf_are_unsupported() {
    let good = bootstrap(&[(3, PASSWORD)]).encode();
    let mut suite = good.clone();
    assert_eq!(&suite[1..5], [0, 0, 1, 2]); // format 0, suite 2
    suite[4] = 1;
    assert!(matches!(Bootstrap::decode(&suite), Err(VaultError::UnsupportedFormat)));
}

#[test]
fn digests_are_separated_by_kind() {
    assert!(digest(ObjectKind::ItemKey, b"x") != digest(ObjectKind::Manifest, b"x"));
}

#[test]
fn slot_purposes_have_different_contexts() {
    let b = bootstrap(&[(3, PASSWORD), (3, SlotKind::Recovery)]);
    assert!(b.slots[0].context.aad() != b.slots[1].context.aad());
}

fn full_item() -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::Login, "t");
    p.totp = Some(Totp::new(vec![1, 2, 3]));
    p.urls.push(Site::exact("https://example.test"));
    p.fields.push(Field { name: "f".into(), value: "v".into(), hidden: true });
    p.passkeys.push(Passkey {
        rp_id: "example.test".into(),
        credential_id: vec![1; 16],
        user_handle: vec![2; 8],
        user_name: "u".into(),
        private_key: [3; 32],
    });
    p
}

#[test]
fn items_have_one_encoding() {
    let good = full_item().encode().unwrap();
    assert!(*ItemPayload::decode(&good).unwrap().encode().unwrap() == *good);
    for i in 0..good.len() * 8 {
        let mut b = good.to_vec();
        b[i / 8] ^= 1 << (i % 8);
        if let Ok(x) = ItemPayload::decode(&b) {
            assert!(*x.encode().unwrap() == b);
        }
    }
    for n in 0..good.len() {
        assert!(ItemPayload::decode(&good[..n]).is_err());
    }
}

#[test]
fn unusable_codes_and_passkeys_are_never_stored() {
    let changes: [fn(&mut ItemPayload); 9] = [
        |p| p.totp = Some(Totp::new(vec![])),
        |p| p.totp.as_mut().unwrap().digits = 5,
        |p| p.totp.as_mut().unwrap().digits = 9,
        |p| p.totp.as_mut().unwrap().period = 0,
        |p| p.passkeys[0].rp_id.clear(),
        |p| p.passkeys[0].credential_id.truncate(15),
        |p| p.passkeys[0].user_handle.clear(),
        |p| p.passkeys[0].user_handle = vec![0; 65],
        |p| p.fields[0].name = "x".repeat(limits::SHORT_FIELD + 1),
    ];
    for change in changes {
        let mut p = full_item();
        change(&mut p);
        assert!(matches!(p.encode(), Err(VaultError::ResourceLimit)));
    }
}

#[test]
fn the_largest_lists_fit_their_reserved_buffer() {
    let mut p = full_item();
    for _ in 1..limits::PASSKEYS {
        let mut q = full_item();
        p.passkeys.append(&mut q.passkeys);
    }
    for _ in 1..limits::FIELDS {
        let mut q = full_item();
        p.fields.append(&mut q.fields);
    }
    let b = p.encode().unwrap();
    assert!(ItemPayload::decode(&b).is_ok());
    let mut q = full_item();
    p.fields.append(&mut q.fields);
    assert!(p.encode().is_err());
}
