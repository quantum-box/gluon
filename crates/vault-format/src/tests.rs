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
    assert_eq!(&suite[1..5], [0, 1, 1, 1]); // format 1, suite 1
    suite[4] = 2;
    assert!(matches!(Bootstrap::decode(&suite), Err(VaultError::UnsupportedFormat)));
}

#[test]
fn a_new_kind_of_lock_is_unsupported_and_not_damage() {
    let with = |purpose: u64, kdf: u64, fields: u64| {
        let mut w = start_envelope(ObjectKind::Bootstrap, 4);
        w.f(3).bytes(&[1; 16]).f(4).bytes(&[2; 16]).f(5).u64(1).f(6).array(1);
        w.map(fields).f(0).bytes(&[3; 16]).f(1).u64(purpose).f(2).u64(kdf);
        Bootstrap::decode(&w.finish_public()).err()
    };
    let known = Purpose::PasswordRootSlot as u64;
    assert_eq!(with(known, 2, 9), Some(VaultError::UnsupportedFormat));
    assert_eq!(with(99, 1, 9), Some(VaultError::UnsupportedFormat));
    assert_eq!(with(known, 1, 9), Some(VaultError::IntegrityFailure));
}

/// Whatever else a later version changes, it is recognised as later and not taken for damage.
#[test]
fn another_version_is_told_apart_from_damage() {
    let head = |version: u64, fields: u64| {
        let mut w = Writer::default();
        w.map(fields).f(0).u64(version).f(1).text("anything");
        w.finish_public()
    };
    for fields in [2, 7, 30] {
        for (version, why) in [(0, VaultError::TrialFormat), (1, VaultError::IntegrityFailure), (2, VaultError::UnsupportedFormat), (u64::MAX, VaultError::UnsupportedFormat)] {
            let b = head(version, fields);
            assert_eq!(Bootstrap::decode(&b).err(), Some(why));
            assert_eq!(ArchiveHeader::decode(&b).err(), Some(why));
            assert_eq!(ManifestEnvelope::decode(&b).err(), Some(why));
        }
    }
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
    p.rules.push(Rule { id: RuleId([4; 16]), name: "規則".into(), per_hour: 120, allows: Allows::SignGit, until: None });
    for auth in [Auth::Bearer, Auth::Basic, Auth::Header("X-Key".into())] {
        p.rules.insert(0, Rule { id: RuleId([5; 16]), name: "h".into(), per_hour: 1, allows: Allows::Http(http(auth)), until: None });
    }
    p
}

fn shelved() -> ItemPayload {
    let mut p = full_item();
    (p.shelf.favorite, p.shelf.tags) = (true, vec!["札".into(), "b".into()]);
    p.shelf.earlier = vec![Earlier { secret: "old".into(), until: 300 }];
    p
}

#[test]
fn the_name_of_a_vault_needs_schema_6() {
    let mut p = ItemPayload::new(ItemKind::Vault, "仕事");
    p.username = "0123".into();
    let b = p.encode().unwrap();
    assert_eq!(p.schema(), 6);
    assert!(*ItemPayload::decode(6, &b).unwrap().encode().unwrap() == *b);
    for schema in 1..6 {
        assert!(ItemPayload::decode(schema, &b).is_err());
    }
    for lower in [shelved(), full_item()] {
        assert!(ItemPayload::decode(6, &lower.encode().unwrap()).is_err());
    }
}

/// Everything of schema 5 that an item which the owner sees can have.
fn placed() -> ItemPayload {
    let mut p = shelved();
    (p.shelf.trashed, p.shelf.place, p.shelf.created, p.shelf.changed, p.shelf.binder) = (Some(400), "仕事".into(), 100, 300, Some([6; 16]));
    p.shelf.keep(Part::Username, "", "was", false, 200);
    p.shelf.keep(Part::Field, "f", "v0", true, 300);
    p
}

fn piece() -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::File, "a.pdf");
    p.shelf.binder = Some([6; 16]);
    p.piece = Some(Piece { file: [7; 16], index: 1, total: 2, data: vec![1, 2, 3] });
    p
}

/// An older program would fill in what is in the trash, and drop the rest.
#[test]
fn each_part_of_schema_5_needs_its_number() {
    let changes: [fn(&mut ItemPayload); 8] = [
        |p| p.shelf.trashed = Some(0),
        |p| p.shelf.place = "a".into(),
        |p| p.shelf.created = 1,
        |p| p.shelf.changed = 1,
        |p| p.shelf.keep(Part::Notes, "", "n", false, 0),
        |p| p.shelf.binder = Some([0; 16]),
        |p| p.kind = ItemKind::Made,
        |p| (p.kind, p.piece) = (ItemKind::File, piece().piece.clone()),
    ];
    for f in changes {
        for mut p in [full_item(), shelved(), ending()] {
            f(&mut p);
            let b = p.encode().unwrap();
            assert_eq!(p.schema(), 5);
            let back = ItemPayload::decode(5, &b).unwrap();
            assert!(back.shelf == p.shelf && back.piece == p.piece && back.kind == p.kind && *back.encode().unwrap() == *b);
            for schema in 1..5 {
                assert!(ItemPayload::decode(schema, &b).is_err());
            }
        }
    }
    assert!(ItemPayload::decode(5, &shelved().encode().unwrap()).is_err(), "that is schema 2");
}

#[test]
fn unusable_places_and_pieces_are_never_stored() {
    let broken: [fn(&mut ItemPayload); 9] = [
        |p| p.shelf.place = " a".into(),
        |p| p.shelf.place = "札".repeat(limits::TAG_NAME + 1),
        |p| p.shelf.replaced[0].value.clear(),
        |p| p.shelf.replaced[1].name = "x".into(),
        |p| p.shelf.replaced = vec![p.shelf.replaced[0].clone(); limits::REPLACED + 1],
        |p| p.kind = ItemKind::File,
        |p| p.piece = piece().piece.clone(),
        |p| (p.kind, p.piece) = (ItemKind::File, Some(Piece { file: [0; 16], index: 2, total: 2, data: vec![] })),
        |p| (p.kind, p.piece) = (ItemKind::File, Some(Piece { file: [0; 16], index: 0, total: 1, data: vec![0; limits::FILE_PIECE + 1] })),
    ];
    for f in broken {
        let mut p = placed();
        f(&mut p);
        assert!(p.encode().is_err());
    }
}

/// What was there before must never keep the owner from a change.
#[test]
fn the_oldest_parts_give_way_when_an_item_is_full() {
    let mut p = ItemPayload::new(ItemKind::Note, "n");
    let text = |n: u8| String::from_utf8(vec![b'a' + n; 400 << 10]).unwrap();
    p.notes = text(0);
    for n in 1..4 {
        p.shelf.keep(Part::Notes, "", &text(n), false, n.into());
    }
    assert!(p.encode().is_err());
    p.make_room();
    assert!(p.encode().is_ok() && p.shelf.replaced.len() == 1 && p.shelf.replaced[0].until == 3);
    for n in 0..30 {
        p.shelf.keep(Part::Field, "f", &format!("{}", n % 25), false, n);
    }
    assert!(p.shelf.replaced.len() == limits::REPLACED && p.shelf.replaced[0].value == "4");
}

/// One rule with an end among others without, and nothing on the shelf.
fn ending() -> ItemPayload {
    let mut p = full_item();
    p.rules[1].until = Some(1_800_000_000);
    p
}

/// An older program must not take a rule with an end for one without.
#[test]
fn the_end_of_a_rule_needs_a_number_of_its_own() {
    let p = ending();
    let b = p.encode().unwrap();
    assert_eq!(p.schema(), 3);
    assert!(ItemPayload::decode(3, &b).unwrap().rules == p.rules);
    for schema in [1, 2] {
        assert!(ItemPayload::decode(schema, &b).is_err());
    }
    let mut both = ending();
    both.shelf = shelved().shelf.clone();
    let back = ItemPayload::decode(3, &both.encode().unwrap()).unwrap();
    assert!(back.shelf == both.shelf && back.rules == both.rules);
    // What needs less must not come under this number, or it would have two encodings.
    assert!(ItemPayload::decode(3, &shelved().encode().unwrap()).is_err());
}

/// An older program would not know what they are, and must not take them for something else.
#[test]
fn cards_and_addresses_need_a_number_of_their_own() {
    for (kind, number) in [(ItemKind::Card, 5), (ItemKind::Address, 6)] {
        for mut p in [full_item(), shelved(), ending()] {
            p.kind = kind;
            let b = p.encode().unwrap();
            assert_eq!((p.schema(), b[2]), (4, number));
            let back = ItemPayload::decode(4, &b).unwrap();
            assert!(back.kind == kind && *back.encode().unwrap() == *b);
            for schema in 1..4 {
                assert!(ItemPayload::decode(schema, &b).is_err());
            }
        }
    }
    let mut p = full_item();
    p.fields.push(Field { name: part::EXPIRY.into(), value: String::new(), hidden: false });
    assert!(p.field("f") == Some("v") && p.field(part::EXPIRY).is_none());
    assert!(ItemPayload::decode(4, &full_item().encode().unwrap()).is_err(), "that is schema 1");
}

#[test]
fn an_item_is_written_with_the_lowest_number_that_holds_it() {
    let (plain, new) = (full_item(), shelved());
    assert_eq!((plain.schema(), new.schema()), (1, 2));
    assert!(ItemPayload::decode(2, &plain.encode().unwrap()).is_err());
    assert!(ItemPayload::decode(1, &new.encode().unwrap()).is_err());
    let mut nothing = new.encode().unwrap().to_vec();
    let at = nothing.len() - 26;
    assert_eq!(nothing[at..at + 6], [10, 0xa4, 0, 1, 1, 0]);
    nothing.truncate(at);
    nothing.extend([10, 0xa4, 0, 0, 1, 0, 2, 0x80, 3, 0x80]);
    assert!(matches!(ItemPayload::decode(2, &nothing), Err(VaultError::IntegrityFailure)), "that is schema 1");
}

#[test]
fn unusable_tags_and_empty_secrets_from_before_are_never_stored() {
    let broken: [fn(&mut Shelf); 6] = [
        |s| s.tags[0] = String::new(),
        |s| s.tags[0] = " a".into(),
        |s| s.tags[0] = "b".into(),
        |s| s.tags[0] = "a\nb".into(),
        |s| s.tags[0] = "札".repeat(limits::TAG_NAME + 1),
        |s| s.earlier[0].secret = String::new(),
    ];
    for f in broken {
        let mut p = shelved();
        f(&mut p.shelf);
        assert!(p.encode().is_err());
    }
    let mut s = Shelf::default();
    for n in 0..40 {
        s.remember(&format!("{}", n % 30), n);
    }
    assert!(s.is_valid() && s.earlier.len() == limits::EARLIER && s.earlier[0].secret == "9");
}

fn http(auth: Auth) -> Http {
    Http { host: "a.test".into(), port: 443, methods: 63, path: "/*".into(), auth, max_body: limits::HTTP_BODY }
}

#[test]
fn items_have_one_encoding() {
    for p in [full_item(), shelved(), ending(), placed(), piece()] {
        let (schema, good) = (p.schema(), p.encode().unwrap());
        assert!(*ItemPayload::decode(schema, &good).unwrap().encode().unwrap() == *good);
        for i in 0..good.len() * 8 {
            let mut b = good.to_vec();
            b[i / 8] ^= 1 << (i % 8);
            if let Ok(x) = ItemPayload::decode(schema, &b) {
                assert!(*x.encode().unwrap() == b);
            }
        }
        for n in 0..good.len() {
            assert!(ItemPayload::decode(schema, &good[..n]).is_err());
        }
    }
}

#[test]
fn unusable_codes_passkeys_and_rules_are_never_stored() {
    fn first(p: &mut ItemPayload) -> &mut Http {
        let Allows::Http(h) = &mut p.rules[0].allows else { panic!() };
        h
    }
    let changes: [fn(&mut ItemPayload); 26] = [
        |p| p.totp = Some(Totp::new(vec![])),
        |p| p.totp.as_mut().unwrap().digits = 5,
        |p| p.totp.as_mut().unwrap().digits = 9,
        |p| p.totp.as_mut().unwrap().period = 0,
        |p| p.passkeys[0].rp_id.clear(),
        |p| p.passkeys[0].credential_id.truncate(15),
        |p| p.passkeys[0].user_handle.clear(),
        |p| p.passkeys[0].user_handle = vec![0; 65],
        |p| p.fields[0].name = "x".repeat(limits::SHORT_FIELD + 1),
        |p| p.rules[0].name = " ".into(),
        |p| p.rules[0].name = "a\nb".into(),
        |p| p.rules[0].name = "規".repeat(limits::RULE_NAME + 1),
        |p| p.rules[0].per_hour = 0,
        |p| p.rules[0].per_hour = limits::RULE_PER_HOUR + 1,
        |p| p.rules = vec![p.rules[0].clone(); limits::RULES + 1],
        |p| first(p).host.clear(),
        |p| first(p).host = "a".repeat(limits::HTTP_HOST + 1),
        |p| first(p).port = 0,
        |p| first(p).methods = 0,
        |p| first(p).methods = 64,
        |p| first(p).path.clear(),
        |p| first(p).path = "/".repeat(limits::HTTP_PATH + 1),
        |p| first(p).max_body = limits::HTTP_BODY + 1,
        |p| first(p).auth = Auth::Header(String::new()),
        |p| first(p).auth = Auth::Header("a".repeat(limits::HTTP_HEADER_NAME + 1)),
        |p| first(p).methods = u64::MAX,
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
    let widest = Http {
        host: "h".repeat(limits::HTTP_HOST),
        port: u16::MAX,
        path: "p".repeat(limits::HTTP_PATH),
        ..http(Auth::Header("n".repeat(limits::HTTP_HEADER_NAME)))
    };
    p.rules = vec![Rule { id: RuleId([4; 16]), name: "規".repeat(limits::RULE_NAME), per_hour: limits::RULE_PER_HOUR, allows: Allows::Http(widest), until: Some(u64::MAX) }; limits::RULES];
    let b = p.encode().unwrap();
    assert!(ItemPayload::decode(3, &b).is_ok());
    let mut q = full_item();
    p.fields.append(&mut q.fields);
    assert!(p.encode().is_err());
}

/// A kind of rule from a later version must not be taken for one that is known here.
#[test]
fn a_stored_rule_without_a_sensible_limit_is_refused() {
    let mut p = ItemPayload::new(ItemKind::SshKey, "x");
    p.rules.push(Rule { id: RuleId([7; 16]), name: "r".into(), per_hour: 23, allows: Allows::SignGit, until: None });
    let mut b = p.encode().unwrap().to_vec();
    // The number, then the last field.
    let at = b.len() - 5;
    assert_eq!(b[at..], [23, 3, 0xa1, 0, 1]);
    b[at] = 0;
    assert!(matches!(ItemPayload::decode(format::FIRST_SCHEMA, &b), Err(VaultError::IntegrityFailure)));
}

#[test]
fn an_unknown_kind_of_rule_is_refused() {
    let good = full_item().encode().unwrap();
    assert_eq!(good[good.len() - 3..], [0xa1, 0, 1]);
    let mut b = good.to_vec();
    *b.last_mut().unwrap() = 3;
    assert!(matches!(ItemPayload::decode(format::FIRST_SCHEMA, &b), Err(VaultError::UnsupportedFormat)));
    let mut b = good.to_vec();
    let at = b.len() - 3;
    b[at] = 0xa2;
    b.extend([1, 1]);
    assert!(matches!(ItemPayload::decode(format::FIRST_SCHEMA, &b), Err(VaultError::UnsupportedFormat)));
}

/// Numbers whose meaning no test of reading back what was written would miss.
#[test]
fn stored_numbers_keep_their_meaning() {
    assert_eq!(Http::METHODS, ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]);
    for (freshness, number) in [(Freshness::Unknown, 0), (Freshness::MatchesKnown, 1), (Freshness::DiffersFromKnown, 2)] {
        let origin = Some(Origin { vault: VaultId([1; 16]), commit: CommitId([2; 16]), head: Digest([3; 32]), freshness });
        let b = Manifest { bootstrap: Digest([4; 32]), items: Default::default(), receipts: vec![], origin }.encode().unwrap();
        assert_eq!(b[b.len() - 2..], [3, number]);
        assert!(Manifest::decode(&b).unwrap().origin == origin);
    }
}
