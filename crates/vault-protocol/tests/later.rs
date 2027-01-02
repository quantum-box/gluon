//! A rehearsal of the next change to the format, with this program as its next version might be: items get
//! one more field. It reads what schemas 1 to 6 wrote, and moves a vault on without a moment in which it is lost.
//!
//! cargo test -p vault-protocol --features rehearsal --test later

mod formats;

use formats::*;
use std::cell::Cell;
use std::fs;
use vault_crypto::*;
use vault_format::*;
use vault_platform::{Checkpoint, CheckpointStore, FileCheckpoint};
use vault_protocol::*;
use vault_store::{Change, Staging, Storage, Store};
use vault_types::*;

const BY_PASSWORD: Credential<'static> = Credential::Password(PASSWORD);

fn load(c: &Copied) -> Vault<Store, FileCheckpoint> {
    Vault::load(&c.at("vault"), c.note(), Box::new(OsEntropy)).unwrap()
}

/// What an older program looks at first.
fn needs(c: &Copied) -> u64 {
    let store = Store::open(&c.at("vault")).unwrap();
    ManifestEnvelope::decode(&store.object(&store.head().unwrap(), limits::MANIFEST).unwrap()).unwrap().context.schema
}

fn secrets<S: Storage, C: CheckpointStore>(v: &Vault<S, C>, s: &Session) -> Vec<Vec<u8>> {
    let mut all: Vec<_> = v.items(s).unwrap().into_iter().map(|id| v.read(s, id).unwrap().1.encode().unwrap().to_vec()).collect();
    all.sort();
    all
}

fn of_version_1() -> Vec<Vec<u8>> {
    let mut all: Vec<_> = contents().iter().map(|p| p.encode().unwrap().to_vec()).collect();
    all.sort();
    all
}

fn new_kind() -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::Login, "later");
    p.later = "only a later version knows this".into();
    p
}

#[test]
fn an_old_vault_is_read_and_stays_readable_for_the_old_program_until_something_new_is_in_it() {
    let c = Copied::of("v1");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert!(secrets(&v, &s) == of_version_1());
    assert!(c.is_untouched("v1"));
    let old = v.put(&s, RequestId([1; 16]), ItemId([1; 16]), None, &ItemPayload::new(ItemKind::Note, "nothing new")).unwrap();
    drop(v);
    assert_eq!(needs(&c), 1);

    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    v.put(&s, RequestId([2; 16]), ItemId([1; 16]), Some(old.revision), &new_kind()).unwrap();
    drop(v);
    assert_eq!(needs(&c), format::SCHEMA + 1);
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert!(v.read(&s, ItemId([1; 16])).unwrap().1.later == new_kind().later);

    // It goes with the item wherever that goes.
    v.backup(&s, &c.at("copy"), BY_PASSWORD).unwrap();
    let new = Copied(tempfile::tempdir().unwrap());
    restore(&c.at("copy"), BY_PASSWORD, None, &new.at("vault"), &mut new.note(), PASSWORD, &OsEntropy).unwrap();
    assert_eq!(needs(&new), format::SCHEMA + 1);
    let (rotation, code) = v.prepare_rotation(&s, BY_PASSWORD).unwrap();
    assert!(v.rotate(&s, rotation, &Key::from_code(&code).unwrap(), b"another").unwrap());
    drop(v);
    assert_eq!(needs(&c), format::SCHEMA + 1);

    // The number never goes down: a backup or an older list may still hold what needed it.
    let mut v = load(&c);
    let s = v.unlock(Credential::Password(b"another")).unwrap();
    let base = v.revision(&s, ItemId([1; 16])).unwrap();
    v.delete(&s, RequestId([3; 16]), ItemId([1; 16]), base).unwrap();
    drop(v);
    assert_eq!(needs(&c), format::SCHEMA + 1);
}

/// The other ways for something new to get in.
#[test]
fn an_import_and_a_rescue_raise_the_number_as_well() {
    let c = Copied::of("v1");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let nothing_new = || ItemPayload::new(ItemKind::Note, "nothing new");
    v.add_all(&s, RequestId([1; 16]), &[nothing_new(), nothing_new()]).unwrap();
    drop(v);
    assert_eq!(needs(&c), 1);
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    v.add_all(&s, RequestId([2; 16]), &[nothing_new(), new_kind(), nothing_new()]).unwrap();
    drop(v);
    assert_eq!(needs(&c), format::SCHEMA + 1);

    let new = Copied(tempfile::tempdir().unwrap());
    let shown = examine(&c.at("vault"), BY_PASSWORD).unwrap();
    assert_eq!((shown.items, shown.lost.len()), (9, 0));
    rescue(&c.at("vault"), BY_PASSWORD, shown, &new.at("vault"), &mut new.note(), PASSWORD, &OsEntropy).unwrap();
    assert_eq!(needs(&new), format::SCHEMA + 1);
    let mut v = load(&new);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let kept = v.items(&s).unwrap().into_iter().filter(|id| v.read(&s, *id).unwrap().1.later == new_kind().later).count();
    assert_eq!(kept, 1);
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Cut {
    BeforeCommit,
    AfterCommit,
    BeforeSettle,
    BeforeNote,
    AfterNote,
    Never,
}

/// The real files, with everything stopping at one moment and staying stopped.
struct Files(Store, Cut, std::rc::Rc<Cell<bool>>);
struct Note(FileCheckpoint, Cut, std::rc::Rc<Cell<bool>>);

fn stop(at: Cut, now: Cut, stopped: &Cell<bool>) -> Result<()> {
    stopped.set(stopped.get() || at == now);
    if stopped.get() { Err(VaultError::Storage) } else { Ok(()) }
}

impl Storage for Files {
    fn bootstrap(&self) -> Result<Vec<u8>> {
        self.0.bootstrap()
    }
    fn head(&self) -> Result<Digest> {
        self.0.head()
    }
    fn contains(&self, d: &Digest) -> Result<bool> {
        self.0.contains(d)
    }
    fn object(&self, d: &Digest, max: usize) -> Result<Vec<u8>> {
        self.0.object(d, max)
    }
    fn commit(&mut self, change: &Change<'_>) -> Result<()> {
        stop(self.1, Cut::BeforeCommit, &self.2).map_err(|_| VaultError::Indeterminate)?;
        self.0.commit(change)?;
        stop(self.1, Cut::AfterCommit, &self.2).map_err(|_| VaultError::Indeterminate)
    }
    fn settle(&self) -> Result<()> {
        stop(self.1, Cut::BeforeSettle, &self.2)?;
        self.0.settle()
    }
    type Stage = Staging;
    fn stage(&self) -> Result<Staging> {
        self.0.stage()
    }
    fn replace(&mut self, stage: Staging) -> Result<()> {
        self.0.replace(stage)
    }
}

impl CheckpointStore for Note {
    fn load(&self) -> Result<Option<Checkpoint>> {
        self.0.load()
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        stop(self.1, Cut::BeforeNote, &self.2)?;
        self.0.save(c)?;
        stop(self.1, Cut::AfterNote, &self.2)
    }
}

/// The step to the newer number is one ordinary save. What a power cut does inside that save is in `power.rs`.
#[test]
fn the_step_can_be_cut_at_any_moment() {
    for cut in [Cut::BeforeCommit, Cut::AfterCommit, Cut::BeforeSettle, Cut::BeforeNote, Cut::AfterNote, Cut::Never] {
        let c = Copied::of("v1");
        let stopped = std::rc::Rc::new(Cell::new(false));
        let files = Files(Store::open(&c.at("vault")).unwrap(), cut, stopped.clone());
        let mut v = Vault::new(files, Note(c.note(), cut, stopped), Box::new(OsEntropy)).unwrap();
        let s = v.unlock(BY_PASSWORD).unwrap();
        let saved = v.put(&s, RequestId([1; 16]), ItemId([1; 16]), None, &new_kind());
        drop(v);

        let there = cut != Cut::BeforeCommit;
        assert_eq!(saved.is_ok(), there && cut != Cut::AfterCommit, "{cut:?}");
        assert_eq!(needs(&c), if there { format::SCHEMA + 1 } else { 1 }, "{cut:?}");
        let mut v = load(&c);
        let s = v.unlock(BY_PASSWORD).unwrap();
        assert_eq!(v.status(&s), Ok(Status::Normal));
        let mut want = of_version_1();
        if there {
            want.push(new_kind().encode().unwrap().to_vec());
            want.sort();
        }
        assert!(secrets(&v, &s) == want, "{cut:?}");
        // And on it goes.
        v.put(&s, RequestId([2; 16]), ItemId([2; 16]), None, &new_kind()).unwrap();
    }
}

#[test]
fn a_vault_of_version_2_is_read_the_same_way() {
    let c = Copied::of("v2");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let item = v.items(&s).unwrap().into_iter().find(|i| v.read(&s, *i).unwrap().1.schema() == 2).unwrap();
    let (base, mut p) = v.read(&s, item).unwrap();
    assert!(p.shelf == shelf());
    p.later = new_kind().later.clone();
    v.put(&s, RequestId([3; 16]), item, Some(base), &p).unwrap();
    drop(v);
    assert_eq!(needs(&c), format::SCHEMA + 1);
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let p = v.read(&s, item).unwrap().1;
    assert!(p.shelf == shelf() && p.later == new_kind().later);
}

#[test]
fn rules_with_an_end_are_read_the_same_way() {
    let c = Copied::of("v3");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let item = v.items(&s).unwrap().into_iter().find(|i| v.read(&s, *i).unwrap().1.schema() == 3).unwrap();
    let (base, mut p) = v.read(&s, item).unwrap();
    p.later = new_kind().later.clone();
    v.put(&s, RequestId([3; 16]), item, Some(base), &p).unwrap();
    let p = v.read(&s, item).unwrap().1;
    assert!(p.rules == ending() && p.later == new_kind().later);
}

#[test]
fn cards_and_addresses_are_read_the_same_way() {
    let c = Copied::of("v4");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    for item in v.items(&s).unwrap().into_iter().filter(|i| v.read(&s, *i).unwrap().1.schema() == 4).collect::<Vec<_>>() {
        let (base, mut p) = v.read(&s, item).unwrap();
        p.later = new_kind().later.clone();
        v.put(&s, RequestId(item.0.map(|b| !b)), item, Some(base), &p).unwrap();
        let mut p = v.read(&s, item).unwrap().1;
        assert!(p.later == new_kind().later);
        p.later.clear();
        let want = if p.kind == ItemKind::Card { card() } else { address() };
        assert!(*p.encode().unwrap() == *want.encode().unwrap());
    }
}

#[test]
fn what_schema_5_added_is_read_the_same_way() {
    let c = Copied::of("v5");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    for item in v.items(&s).unwrap().into_iter().filter(|i| v.read(&s, *i).unwrap().1.schema() == 5).collect::<Vec<_>>() {
        let (base, mut p) = v.read(&s, item).unwrap();
        p.later = new_kind().later.clone();
        v.put(&s, RequestId(item.0.map(|b| !b)), item, Some(base), &p).unwrap();
        let mut p = v.read(&s, item).unwrap().1;
        assert!(p.later == new_kind().later);
        p.later.clear();
        assert!(placed().iter().any(|want| *p.encode().unwrap() == *want.encode().unwrap()));
    }
}

#[test]
fn the_name_of_a_vault_is_read_the_same_way() {
    let c = Copied::of("v6");
    let mut v = load(&c);
    let s = v.unlock(BY_PASSWORD).unwrap();
    let item = v.items(&s).unwrap().into_iter().find(|i| v.read(&s, *i).unwrap().1.schema() == 6).unwrap();
    let (base, mut p) = v.read(&s, item).unwrap();
    p.later = new_kind().later.clone();
    v.put(&s, RequestId([61; 16]), item, Some(base), &p).unwrap();
    let mut p = v.read(&s, item).unwrap().1;
    assert!(p.later == new_kind().later);
    p.later.clear();
    assert!(*p.encode().unwrap() == *named().encode().unwrap());
}

/// This made `vectors/later`, once for each number, which today's program must refuse. Refuses to replace anything.
#[test]
#[ignore = "only for making the files the first time"]
fn make() {
    let to = stored("later");
    fs::create_dir(&to).unwrap();
    let c = Copied::of("v1");
    let mut v = Vault::load(&c.at("vault"), c.note(), Box::new(Fixed(Cell::new(5)))).unwrap();
    let s = v.unlock(BY_PASSWORD).unwrap();
    v.put(&s, RequestId([1; 16]), ItemId([1; 16]), None, &new_kind()).unwrap();
    v.backup(&s, &to.join("backup"), BY_PASSWORD).unwrap();
    drop(v);
    for name in ["vault", "checkpoint"] {
        fs::copy(c.at(name), to.join(name)).unwrap();
    }
}

