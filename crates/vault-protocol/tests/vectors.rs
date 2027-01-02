//! Files made once by version 1, by a trial version before it, and by a stand-in for the next version.
//!
//! If a test here fails, this program can no longer read what people have stored, or writes it differently.
//! Do not make the files again: undo the change, or make it as docs/adr/0005-lasting-format.md says.

mod formats;

use formats::*;
use std::cell::Cell;
use std::fs;
use vault_crypto::*;
use vault_format::*;
use vault_platform::{CheckpointStore, FileCheckpoint};
use vault_protocol::*;
use vault_store::Store;
use vault_types::*;

const BY_PASSWORD: Credential<'static> = Credential::Password(PASSWORD);

fn err<T>(r: Result<T>) -> VaultError {
    r.err().expect("must be refused")
}

fn load(c: &Copied) -> Vault<Store, FileCheckpoint> {
    Vault::load(&c.at("vault"), c.note(), Box::new(OsEntropy)).unwrap()
}

fn code(c: &Copied) -> String {
    fs::read_to_string(c.at("recovery-code")).unwrap().trim_end().into()
}

fn read_all(v: &Vault<Store, FileCheckpoint>, s: &Session) -> Vec<ItemPayload> {
    let mut all: Vec<_> = v.items(s).unwrap().into_iter().map(|id| v.read(s, id).unwrap().1).collect();
    all.sort_by_key(|p| p.kind as u64);
    all
}

fn is_what_was_stored(found: &[ItemPayload]) {
    let want = contents();
    assert_eq!(found.len(), want.len());
    for (a, b) in found.iter().zip(&want) {
        assert!(*a.encode().unwrap() == *b.encode().unwrap(), "{}", b.title);
        assert_eq!(a.schema(), 1);
    }
}

/// SHA-256 of what is inside each encrypted item, without the padding.
const INSIDE: [&str; 4] = [
    "3a9301affd0e08fcaccefb69b00b53f19aee8aee820cf607d731557ee7113621",
    "d1e02b03d908bbcd5063c5c9ed79a13922a9d56434001c5ba98ba0ec50ecfffc",
    "d5dbccc91f8c35e08413979fb8a2a015d392ecdf13414b75c6ed8b060b3ef6ed",
    "d58885e5ff474fa562ac0b0971281ef10c313b4f99166755befa0a38d7b5689f",
];

#[test]
fn a_vault_of_version_1_opens_by_both_ways_and_goes_on_being_used() {
    let c = Copied::of("v1");
    let secret = Key::from_code(&code(&c)).unwrap();
    assert_eq!(*secret.to_code(), code(&c));
    for by in [BY_PASSWORD, Credential::Recovery(&secret)] {
        let mut v = load(&c);
        let s = v.unlock(by).unwrap();
        assert_eq!(v.status(&s), Ok(Status::Normal));
        assert_eq!(v.sequence(&s), Ok(11));
        assert_eq!(v.origin(&s).unwrap().unwrap().freshness, Freshness::MatchesKnown);
        let all = read_all(&v, &s);
        is_what_was_stored(&all);
        let inside: Vec<String> = all.iter().map(|p| Digest(intent_digest(&p.encode().unwrap())).0.iter().map(|b| format!("{b:02x}")).collect()).collect();
        assert_eq!(inside, INSIDE);
    }
    assert!(c.is_untouched("v1"), "reading must not change anything");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    v.put(&s, RequestId([1; 16]), ItemId([1; 16]), None, &ItemPayload::new(ItemKind::Note, "new")).unwrap();
    drop(v);
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert_eq!(v.items(&s).unwrap().len(), 5);
}

/// What a request asked for is remembered as a hash. After an update, the same one must still be known.
#[test]
fn requests_that_version_1_carried_out_are_not_carried_out_again() {
    let c = Copied::of("v1");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let (gone, again, more) = passing();
    let first = v.put(&s, RequestId([20; 16]), ItemId([5; 16]), None, &gone).unwrap();
    let second = v.put(&s, RequestId([21; 16]), ItemId([5; 16]), Some(first.revision), &again).unwrap();
    assert!(first.revision != second.revision);
    v.delete(&s, RequestId([22; 16]), ItemId([5; 16]), second.revision).unwrap();
    assert_eq!(v.add_all(&s, RequestId([23; 16]), &more), Ok(true));
    assert_eq!(v.add_all(&s, RequestId([23; 16]), &more[..1]), Err(VaultError::RequestIdReused));
    assert_eq!(v.items(&s).unwrap().len(), 4);
    assert!(c.is_untouched("v1"));
}

/// Items that came and went while `vectors/v1` was made, and left only their receipts.
fn passing() -> (ItemPayload, ItemPayload, [ItemPayload; 2]) {
    let note = |title| ItemPayload::new(ItemKind::Note, title);
    (note("gone"), note("gone again"), [note("one of two"), note("two of two")])
}

#[test]
fn a_backup_of_version_1_is_verified_and_restored() {
    let c = Copied::of("v1");
    let secret = Key::from_code(&code(&c)).unwrap();
    let known = c.note().load().unwrap();
    for by in [BY_PASSWORD, Credential::Recovery(&secret)] {
        let r = verify_backup(&c.at("backup"), by, known.as_ref()).unwrap();
        assert_eq!((r.items, r.freshness), (4, Freshness::MatchesKnown));
    }
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy).unwrap();
    let mut v = load(&new);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    assert_eq!(v.items(&s).unwrap().len(), 4);
}

/// Reading alone would not notice a program that writes something else than it did.
#[test]
fn what_version_1_wrote_is_written_the_same_way_today() {
    let c = Copied::of("v1");
    let file = fs::read(c.at("backup")).unwrap();
    let (mut frames, mut left) = (Vec::new(), &file[..]);
    while let Some((n, rest)) = left.split_first_chunk::<4>() {
        let (frame, rest) = rest.split_at(u32::from_be_bytes(*n) as usize);
        frames.push(frame);
        left = rest;
    }
    assert_eq!((frames.len(), left.len()), (3 + 4 * 2, 0));
    assert!(ArchiveHeader::decode(frames[0]).unwrap().encode() == frames[0]);
    assert!(Bootstrap::decode(frames[1]).unwrap().encode() == frames[1]);
    assert!(ManifestEnvelope::decode(frames[2]).unwrap().encode() == frames[2]);
    for item in frames[3..].chunks(2) {
        assert!(ItemKeyEnvelope::decode(item[0]).unwrap().encode() == item[0]);
        assert!(ItemVersionEnvelope::decode(item[1]).unwrap().encode() == item[1]);
    }
    let note = c.note().load().unwrap().unwrap();
    fs::remove_file(c.at("checkpoint")).unwrap();
    c.note().save(&note).unwrap();
    assert!(c.is_untouched("v1"));
}

/// The vault of version 1, with one item that needs schema 2.
#[test]
fn a_vault_and_a_backup_with_schema_2_open_and_are_written_the_same_way() {
    let c = Copied::of("v2");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let all: Vec<_> = v.items(&s).unwrap().into_iter().map(|id| v.read(&s, id).unwrap().1).collect();
    let p = all.iter().find(|p| p.title == "kept").unwrap();
    assert_eq!((all.len(), p.schema()), (5, 2));
    assert!(p.shelf == shelf() && p.secret == "dummy-now");
    let inside: String = Digest(intent_digest(&p.encode().unwrap())).0.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(inside, "e6016bb913ad35dd4c1c952e69ea1e614bf49ceeddebbade00c955438e064723");
    drop(v);
    assert!(c.is_untouched("v2"));
    let known = c.note().load().unwrap();
    let r = verify_backup(&c.at("backup"), BY_PASSWORD, known.as_ref()).unwrap();
    assert_eq!((r.items, r.freshness), (5, Freshness::MatchesKnown));
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy).unwrap();
    let mut v = load(&new);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    assert!(v.items(&s).unwrap().into_iter().any(|id| v.read(&s, id).unwrap().1.shelf == shelf()));
}

/// The vault of schema 2, with one item that has a rule with an end.
#[test]
fn a_vault_and_a_backup_with_schema_3_open_and_are_written_the_same_way() {
    let c = Copied::of("v3");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let all: Vec<_> = v.items(&s).unwrap().into_iter().map(|id| v.read(&s, id).unwrap().1).collect();
    let p = all.iter().find(|p| p.title == "ruled").unwrap();
    assert_eq!((all.len(), p.schema()), (6, 3));
    assert!(p.rules == ending() && all.iter().any(|p| p.shelf == shelf()));
    let inside: String = Digest(intent_digest(&p.encode().unwrap())).0.iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(inside, "2b564af4a329910626cc9a30593e312eb7e3f82b903c4c95eec9ec08e01f4774");
    drop(v);
    assert!(c.is_untouched("v3"));
    let known = c.note().load().unwrap();
    let r = verify_backup(&c.at("backup"), BY_PASSWORD, known.as_ref()).unwrap();
    assert_eq!((r.items, r.freshness), (6, Freshness::MatchesKnown));
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy).unwrap();
    let mut v = load(&new);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    assert!(v.items(&s).unwrap().into_iter().all(|id| v.read(&s, id).unwrap().1.rules.is_empty()));
}

/// The vault of schema 3, with a card and an address.
#[test]
fn a_vault_and_a_backup_with_schema_4_open_and_are_written_the_same_way() {
    let c = Copied::of("v4");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let all: Vec<_> = v.items(&s).unwrap().into_iter().map(|id| v.read(&s, id).unwrap().1).collect();
    assert_eq!(all.len(), 8);
    assert!(all.iter().any(|p| p.rules == ending()) && all.iter().any(|p| p.shelf == shelf()));
    for (want, digest) in [
        (card(), "d5069b6bf9972dbea14f897024f2134e8908510873a24a6f6601fad1b1a4b156"),
        (address(), "dd3306837b32359fd2a8e4905652c32deb00191249d5e40527c25c78e22e562e"),
    ] {
        let p = all.iter().find(|p| p.title == want.title).unwrap();
        let bytes = p.encode().unwrap();
        assert!(p.schema() == 4 && *bytes == *want.encode().unwrap());
        assert_eq!(Digest(intent_digest(&bytes)).0.iter().map(|b| format!("{b:02x}")).collect::<String>(), digest);
    }
    drop(v);
    assert!(c.is_untouched("v4"));
    let known = c.note().load().unwrap();
    let r = verify_backup(&c.at("backup"), BY_PASSWORD, known.as_ref()).unwrap();
    assert_eq!((r.items, r.freshness), (8, Freshness::MatchesKnown));
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy).unwrap();
    let mut v = load(&new);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    assert_eq!(v.items(&s).unwrap().into_iter().filter(|id| v.read(&s, *id).unwrap().1.schema() == 4).count(), 2);
}

/// The vault of schema 4, with what schema 5 added.
#[test]
fn a_vault_and_a_backup_with_schema_5_open_and_are_written_the_same_way() {
    let c = Copied::of("v5");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let all: Vec<_> = v.items(&s).unwrap().into_iter().map(|id| v.read(&s, id).unwrap().1).collect();
    assert_eq!(all.len(), 11);
    assert!(all.iter().any(|p| p.rules == ending()) && all.iter().any(|p| p.shelf == shelf()) && all.iter().any(|p| p.kind == ItemKind::Card));
    for (want, digest) in placed().iter().zip([
        "8671c4de83a47dfc05c6fb71c5a0866b204da1b65337213669b733d96b0e8863",
        "66eaf7fa46e3c10f859503b63007d7e3c8b157753aa281dcc1903614889facca",
        "294b4c4c5b8000c76cb9c69d2247c45cd836c15391dd592c4be00add5d6a42f8",
    ]) {
        let p = all.iter().find(|p| p.title == want.title).unwrap();
        let bytes = p.encode().unwrap();
        assert!(p.schema() == 5 && p.shelf == want.shelf && p.piece == want.piece && *bytes == *want.encode().unwrap());
        assert_eq!(Digest(intent_digest(&bytes)).0.iter().map(|b| format!("{b:02x}")).collect::<String>(), digest);
    }
    drop(v);
    assert!(c.is_untouched("v5"));
    let known = c.note().load().unwrap();
    let r = verify_backup(&c.at("backup"), BY_PASSWORD, known.as_ref()).unwrap();
    // Without the piece of a file, and a password that was made: no owner would know them as items.
    assert_eq!((r.items, r.freshness), (9, Freshness::MatchesKnown));
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy).unwrap();
    let mut v = load(&new);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    assert_eq!(v.items(&s).unwrap().into_iter().filter(|id| v.read(&s, *id).unwrap().1.schema() == 5).count(), 3);
}

/// The vault of schema 5, with the name of a vault.
#[test]
fn a_vault_and_a_backup_with_schema_6_open_and_are_written_the_same_way() {
    let c = Copied::of("v6");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let all: Vec<_> = v.items(&s).unwrap().into_iter().map(|id| v.read(&s, id).unwrap().1).collect();
    assert_eq!(all.len(), 12);
    assert!(placed().iter().all(|want| all.iter().any(|p| *p.encode().unwrap() == *want.encode().unwrap())));
    let (p, want) = (all.iter().find(|p| p.schema() == 6).unwrap(), named());
    let bytes = p.encode().unwrap();
    assert!(p.kind == ItemKind::Vault && *bytes == *want.encode().unwrap());
    assert_eq!(Digest(intent_digest(&bytes)).0.iter().map(|b| format!("{b:02x}")).collect::<String>(), "8d564470e7b1787a78cb1cc3f356592f95f6c1522be8d2ad1f5aa38a7f14a8bd");
    drop(v);
    assert!(c.is_untouched("v6"));
    let known = c.note().load().unwrap();
    let r = verify_backup(&c.at("backup"), BY_PASSWORD, known.as_ref()).unwrap();
    assert_eq!((r.items, r.freshness), (9, Freshness::MatchesKnown));
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy).unwrap();
    let mut v = load(&new);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    assert_eq!(v.items(&s).unwrap().into_iter().filter(|id| v.read(&s, *id).unwrap().1.schema() == 6).count(), 1);
}

/// This made `vectors/v6`, once. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make_6() {
    let to = stored("v6");
    fs::create_dir(&to).unwrap();
    let c = Copied::of("v5");
    let mut v = Vault::load(&c.at("vault"), c.note(), rng_from(10)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    v.put(&s, RequestId([30; 16]), ItemId([30; 16]), None, &named()).unwrap();
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

/// This made `vectors/v5`, once. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make_5() {
    let to = stored("v5");
    fs::create_dir(&to).unwrap();
    let c = Copied::of("v4");
    let mut v = Vault::load(&c.at("vault"), c.note(), rng_from(9)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    for (n, p) in (5..).zip(placed()) {
        v.put(&s, RequestId([n; 16]), ItemId([n; 16]), None, &p).unwrap();
    }
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

/// This made `vectors/v4`, once. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make_4() {
    let to = stored("v4");
    fs::create_dir(&to).unwrap();
    let c = Copied::of("v3");
    let mut v = Vault::load(&c.at("vault"), c.note(), rng_from(8)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    for (n, p) in [(3, card()), (4, address())] {
        v.put(&s, RequestId([n; 16]), ItemId([n; 16]), None, &p).unwrap();
    }
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

/// This made `vectors/v3`, once. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make_3() {
    let to = stored("v3");
    fs::create_dir(&to).unwrap();
    let c = Copied::of("v2");
    let mut v = Vault::load(&c.at("vault"), c.note(), rng_from(7)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let mut p = ItemPayload::new(ItemKind::ApiToken, "ruled");
    (p.secret, p.rules) = ("dummy-token-3".into(), ending());
    v.put(&s, RequestId([2; 16]), ItemId([2; 16]), None, &p).unwrap();
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

/// This made `vectors/v2`, once. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make_2() {
    let to = stored("v2");
    fs::create_dir(&to).unwrap();
    let c = Copied::of("v1");
    let mut v = Vault::load(&c.at("vault"), c.note(), rng_from(6)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let mut p = ItemPayload::new(ItemKind::Login, "kept");
    (p.secret, p.shelf) = ("dummy-now".into(), shelf());
    v.put(&s, RequestId([1; 16]), ItemId([1; 16]), None, &p).unwrap();
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

#[test]
fn a_trial_vault_is_called_that_and_left_alone() {
    let c = Copied::of("trial");
    let open = || Vault::load(&c.at("vault"), c.note(), Box::new(OsEntropy)).map(|_| ());
    assert_eq!(err(c.note().load()), VaultError::TrialFormat);
    assert_eq!(err(open()), VaultError::TrialFormat);
    let password = Credential::Password(b"dummy trial password");
    assert_eq!(err(examine(&c.at("vault"), password)), VaultError::TrialFormat);
    assert_eq!(err(verify_backup(&c.at("backup"), password, None)), VaultError::TrialFormat);
    let new = Copied(tempfile::tempdir().unwrap());
    assert_eq!(err(restore(&c.at("backup"), password, None, &new.at("vault"), &mut new.note(), b"another", &OsEntropy)), VaultError::TrialFormat);
    assert!(!new.at("vault").exists());
    assert!(c.is_untouched("trial"));
}

/// The files hold an item with a field that this program has no place for (see `later.rs`). Losing it without
/// a word would be the worst that an old program could do.
#[test]
fn what_a_later_version_wrote_is_refused_whole_and_left_alone() {
    let c = Copied::of("later");
    let mut v = load(&c);
    assert_eq!(err(v.unlock(BY_PASSWORD)), VaultError::UnsupportedFormat);
    // Not taken for a wrong password either, and a wrong one is still told apart.
    assert_eq!(err(v.unlock(Credential::Password(b"wrong"))), VaultError::UnlockFailed);
    drop(v);
    assert_eq!(err(examine(&c.at("vault"), BY_PASSWORD)), VaultError::UnsupportedFormat);
    let (new, shown) = (Copied(tempfile::tempdir().unwrap()), Found { items: 4, lost: vec![], sequence: 12, head: Digest([0; 32]) });
    let mut note = new.note();
    assert_eq!(err(rescue(&c.at("vault"), BY_PASSWORD, shown, &new.at("vault"), &mut note, b"another", &OsEntropy)), VaultError::UnsupportedFormat);
    assert_eq!(err(verify_backup(&c.at("backup"), BY_PASSWORD, None)), VaultError::UnsupportedFormat);
    assert_eq!(err(restore(&c.at("backup"), BY_PASSWORD, None, &new.at("vault"), &mut note, b"another", &OsEntropy)), VaultError::UnsupportedFormat);
    assert!(!new.at("vault").exists());
    assert!(c.is_untouched("later"));
}

/// This made `vectors/v1`, once. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make() {
    let to = stored("v1");
    fs::create_dir(&to).unwrap();
    let rng = || Box::new(Fixed(Cell::new(1)));
    let first = Copied(tempfile::tempdir().unwrap());
    create(&first.at("vault"), &mut first.note(), b"first", &*rng()).unwrap();
    let mut v = Vault::load(&first.at("vault"), first.note(), rng_from(2)).unwrap();
    let s = v.unlock(Credential::Password(b"first")).unwrap();
    v.add_all(&s, RequestId([1; 16]), &contents()).unwrap();
    v.backup(&s, &first.at("backup"), Credential::Password(b"first")).unwrap();

    // Restored, so that it also remembers where it came from.
    let c = Copied(tempfile::tempdir().unwrap());
    let known = first.note().load().unwrap();
    restore(&first.at("backup"), Credential::Password(b"first"), known.as_ref(), &c.at("vault"), &mut c.note(), PASSWORD, &*rng_from(3)).unwrap();
    let mut v = Vault::load(&c.at("vault"), c.note(), rng_from(4)).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    for (n, id) in v.items(&s).unwrap().into_iter().enumerate() {
        let (base, p) = v.read(&s, id).unwrap();
        let want = contents().into_iter().find(|w| w.title == p.title).unwrap(); // with its rules again
        v.put(&s, RequestId([10 + n as u8; 16]), id, Some(base), &want).unwrap();
    }
    let stay = v.items(&s).unwrap();
    let (gone, again, more) = passing();
    let first = v.put(&s, RequestId([20; 16]), ItemId([5; 16]), None, &gone).unwrap();
    let second = v.put(&s, RequestId([21; 16]), ItemId([5; 16]), Some(first.revision), &again).unwrap();
    v.delete(&s, RequestId([22; 16]), ItemId([5; 16]), second.revision).unwrap();
    v.add_all(&s, RequestId([23; 16]), &more).unwrap();
    for (n, id) in v.items(&s).unwrap().into_iter().filter(|id| !stay.contains(id)).enumerate() {
        let base = v.revision(&s, id).unwrap();
        v.delete(&s, RequestId([24 + n as u8; 16]), id, base).unwrap();
    }
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    v.confirm_recovery(&s, &new, &Key::from_code(&code).unwrap()).unwrap();
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    fs::write(to.join("recovery-code"), format!("{}\n", *code)).unwrap();
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

fn rng_from(n: u64) -> Box<Fixed> {
    Box::new(Fixed(Cell::new(n)))
}
