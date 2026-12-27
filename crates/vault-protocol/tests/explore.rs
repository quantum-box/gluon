//! Runs the real vault through every sequence of events up to a fixed length: writes, code changes,
//! crashes at each boundary, lying storage, and an attacker putting back any earlier database.
//! Expected results come from a separate record of what followed what, not from the vault itself.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::rc::Rc;
use std::sync::Arc;
use vault_crypto::{Key, OsEntropy, random};
use vault_format::{ItemKind, ItemPayload};
use vault_platform::{Checkpoint, CheckpointStore, Successor};
use vault_protocol::{Credential, Status, Vault, create};
use vault_store::{Change, Object, Stage, Storage};
use vault_types::*;

const DEPTH: usize = 5;

#[derive(Clone)]
struct Disk {
    bootstrap: Vec<u8>,
    head: Digest,
    objects: BTreeMap<Digest, Vec<u8>>,
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Fault {
    None,
    /// The process dies before the database commit.
    CrashBefore,
    /// The process dies after the commit, before the checkpoint is written.
    CrashAfter,
    /// The checkpoint cannot be written but the process carries on.
    NoCheckpoint,
    /// Storage reports a failure although the commit took effect.
    LostAnswer,
}
const FAULTS: [Fault; 5] = [Fault::None, Fault::CrashBefore, Fault::CrashAfter, Fault::NoCheckpoint, Fault::LostAnswer];
/// Deletion shares its commit with saving, so two outcomes are enough to mix it into every order.
const DELETIONS: [Fault; 2] = [Fault::None, Fault::CrashAfter];

struct Mem(Rc<RefCell<Disk>>, Fault);

impl Storage for Mem {
    fn bootstrap(&self) -> Result<Vec<u8>> {
        Ok(self.0.borrow().bootstrap.clone())
    }
    fn head(&self) -> Result<Digest> {
        Ok(self.0.borrow().head)
    }
    fn contains(&self, d: &Digest) -> Result<bool> {
        Ok(self.0.borrow().objects.contains_key(d))
    }
    fn object(&self, d: &Digest, _: usize) -> Result<Vec<u8>> {
        self.0.borrow().objects.get(d).cloned().ok_or(VaultError::IntegrityFailure)
    }
    fn commit(&mut self, c: &Change<'_>) -> Result<()> {
        if self.1 == Fault::CrashBefore {
            return Err(VaultError::NotCommitted);
        }
        let mut d = self.0.borrow_mut();
        assert!(d.head == c.base);
        for o in c.add {
            assert!(d.objects.insert(o.digest, o.envelope.clone()).is_none());
        }
        for x in c.drop {
            d.objects.remove(x);
        }
        if let Some(b) = c.bootstrap {
            d.bootstrap = b.to_vec();
        }
        d.head = c.head;
        if self.1 == Fault::LostAnswer { Err(VaultError::Indeterminate) } else { Ok(()) }
    }
    fn settle(&self) -> Result<()> {
        Ok(())
    }
    type Stage = MemStage;
    fn stage(&self) -> Result<MemStage> {
        Ok(MemStage(Rc::new(RefCell::new(Disk { bootstrap: vec![], head: Digest([0; 32]), objects: BTreeMap::new() }))))
    }
    fn replace(&mut self, stage: MemStage) -> Result<()> {
        if self.1 == Fault::CrashBefore {
            return Err(VaultError::NotCommitted);
        }
        *self.0.borrow_mut() = stage.0.borrow().clone();
        if self.1 == Fault::LostAnswer { Err(VaultError::Indeterminate) } else { Ok(()) }
    }
}

thread_local! {
    /// What a faulty disk does to the next vault between writing and rereading it.
    static DAMAGE: Cell<Option<fn(&mut Disk)>> = const { Cell::new(None) };
}

struct MemStage(Rc<RefCell<Disk>>);
impl Stage for MemStage {
    type Db = Mem;
    fn add(&mut self, o: &Object) -> Result<()> {
        assert!(self.0.borrow_mut().objects.insert(o.digest, o.envelope.clone()).is_none());
        Ok(())
    }
    fn finish(&mut self, bootstrap: &[u8], head: &Digest) -> Result<Mem> {
        let mut d = self.0.borrow_mut();
        (d.bootstrap, d.head) = (bootstrap.to_vec(), *head);
        if let Some(damage) = DAMAGE.get() {
            damage(&mut d);
        }
        Ok(Mem(self.0.clone(), Fault::None))
    }
}

struct Note(Rc<Cell<Checkpoint>>, Fault);
impl CheckpointStore for Note {
    fn load(&self) -> Result<Option<Checkpoint>> {
        Ok(Some(self.0.get()))
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        if matches!(self.1, Fault::CrashAfter | Fault::NoCheckpoint) {
            return Err(VaultError::Storage);
        }
        self.0.set(*c);
        Ok(())
    }
}

#[derive(Clone)]
struct State {
    parent: Option<Digest>,
    /// None while the item is deleted.
    value: Option<u32>,
    code: Arc<String>,
}

#[derive(Clone)]
struct World {
    disk: Disk,
    note: Checkpoint,
    /// The checkpoint before that, which returns if a power cut undoes the last save.
    older: Checkpoint,
    item: ItemId,
    /// Every database that ever existed. The attacker keeps copies of all of them.
    past: Vec<Disk>,
    record: BTreeMap<Digest, State>,
    next: u32,
}

impl World {
    /// Whether `known` is `head` or one of its last four ancestors.
    fn follows(&self, head: Digest, known: Digest) -> bool {
        std::iter::successors(Some(head), |d| self.record[d].parent).take(5).any(|d| d == known)
    }

    /// Runs `act` in a fresh process and records any new database state it left behind.
    fn run(&mut self, fault: Fault, act: impl FnOnce(&mut Vault<Mem, Note>, &vault_protocol::Session, &State) -> State) {
        let before = self.disk.head;
        let was = self.record[&before].clone();
        // A restart with working storage always comes first, exactly as a user would unlock.
        let (disk, note) = (Rc::new(RefCell::new(self.disk.clone())), Rc::new(Cell::new(self.note)));
        let code = Key::from_code(&was.code).unwrap();
        let allowed = self.follows(before, self.note.head);
        {
            let mut v = Vault::new(Mem(disk.clone(), Fault::None), Note(note.clone(), Fault::None), Box::new(OsEntropy)).unwrap();
            let opened = v.unlock(Credential::Recovery(&code));
            assert_eq!(opened.is_ok(), allowed, "unlock must succeed exactly when nothing known was lost");
            match opened {
                Err(e) => {
                    assert_eq!(e, VaultError::RollbackRejected);
                    assert!(note.get() == self.note, "a refused database must not move the checkpoint");
                    return;
                }
                Ok(s) => assert!(v.read(&s, self.item).ok().map(|(_, p)| p.secret.clone()) == was.value.map(|n| n.to_string())),
            }
        }
        assert!(note.get().head == before);
        let mut v = Vault::new(Mem(disk.clone(), fault), Note(note.clone(), fault), Box::new(OsEntropy)).unwrap();
        let s = v.unlock(Credential::Recovery(&code)).unwrap();
        let new = act(&mut v, &s, &was);
        drop(v);
        self.disk = disk.borrow().clone();
        if note.get() != self.note {
            (self.older, self.note) = (self.note, note.get());
        }
        if self.disk.head != before {
            self.record.insert(self.disk.head, State { parent: Some(before), ..new });
            self.past.push(self.disk.clone());
        }
        assert!(self.follows(self.disk.head, self.note.head), "the checkpoint never runs ahead of the database");
    }

    fn write(&mut self, fault: Fault) {
        let (item, value) = (self.item, self.next);
        self.next += 1;
        self.run(fault, |v, s, was| {
            let mut p = ItemPayload::new(ItemKind::Note, "dummy");
            p.secret = value.to_string();
            let base = v.read(s, item).ok().map(|(base, _)| base);
            let request = RequestId(random(&OsEntropy).unwrap());
            let r = v.put(s, request, item, base, &p);
            match fault {
                Fault::None => assert!(r.unwrap().anchored),
                Fault::CrashBefore => assert_eq!(r, Err(VaultError::NotCommitted)),
                Fault::LostAnswer => {
                    assert_eq!(r, Err(VaultError::Indeterminate));
                    assert_eq!(v.items(s), Err(VaultError::SessionExpired), "an unclear result locks the vault");
                }
                Fault::CrashAfter | Fault::NoCheckpoint => {
                    assert!(!r.unwrap().anchored);
                    // The same request is recognised; a different one has to wait.
                    assert!(v.put(s, request, item, base, &p).is_ok());
                    let other = RequestId(random(&OsEntropy).unwrap());
                    let (now, _) = v.read(s, item).unwrap();
                    assert_eq!(v.put(s, other, item, Some(now), &p), Err(VaultError::AnchorPending));
                }
            }
            State { value: Some(value), ..was.clone() }
        });
    }

    /// Does nothing if the item is already gone.
    fn delete(&mut self, fault: Fault) {
        let item = self.item;
        self.run(fault, |v, s, was| {
            let Ok((base, _)) = v.read(s, item) else { return was.clone() };
            let request = RequestId(random(&OsEntropy).unwrap());
            let r = v.delete(s, request, item, base);
            match fault {
                Fault::CrashBefore => assert_eq!(r, Err(VaultError::NotCommitted)),
                Fault::LostAnswer => assert_eq!(r, Err(VaultError::Indeterminate)),
                _ => {
                    assert_eq!(r.unwrap().anchored, fault == Fault::None);
                    assert_eq!(v.delete(s, request, item, base), r, "a retry is recognised");
                }
            }
            State { value: None, ..was.clone() }
        });
    }

    fn change_code(&mut self, fault: Fault) {
        self.run(fault, |v, s, was| {
            let old = Key::from_code(&was.code).unwrap();
            let (new, code) = v.prepare_recovery(s, Credential::Recovery(&old)).unwrap();
            let done = v.confirm_recovery(s, &new, &Key::from_code(&code).unwrap());
            assert_eq!(done.is_ok(), !matches!(fault, Fault::CrashBefore | Fault::LostAnswer));
            State { code: Arc::new(code.to_string()), ..was.clone() }
        });
    }

    fn explore(&self, left: usize, seen: &mut u64) {
        *seen += 1;
        if left == 0 {
            self.clone().run(Fault::None, |_, _, was| was.clone());
            return;
        }
        for fault in FAULTS {
            let mut w = self.clone();
            w.write(fault);
            w.explore(left - 1, seen);
        }
        for fault in [Fault::None, Fault::CrashAfter] {
            let mut w = self.clone();
            w.change_code(fault);
            w.explore(left - 1, seen);
        }
        if self.older != self.note {
            let mut w = self.clone();
            w.note = w.older;
            w.explore(left - 1, seen);
        }
        for fault in DELETIONS {
            let mut w = self.clone();
            w.delete(fault);
            w.explore(left - 1, seen);
        }
        for old in self.past.iter().filter(|d| d.head != self.disk.head) {
            let mut w = self.clone();
            w.disk = old.clone();
            w.explore(left - 1, seen);
        }
    }
}

fn start() -> World {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("vault.db");
    let note = Rc::new(Cell::new(Checkpoint {
        identity: VaultIdentity { owner: OwnerId([0; 16]), vault: VaultId([0; 16]) },
        head: Digest([0; 32]),
        established: false,
        next: None,
    }));
    const PASSWORD: Credential<'static> = Credential::Password(b"dummy");
    create(&path, &mut Note(note.clone(), Fault::None), b"dummy", &OsEntropy).unwrap();
    let mut v = Vault::load(&path, Note(note.clone(), Fault::None), Box::new(OsEntropy)).unwrap();
    let s = v.unlock(PASSWORD).unwrap();
    let (new, code) = v.prepare_recovery(&s, PASSWORD).unwrap();
    v.confirm_recovery(&s, &new, &Key::from_code(&code).unwrap()).unwrap();
    let item = ItemId(random(&OsEntropy).unwrap());
    let mut p = ItemPayload::new(ItemKind::Note, "dummy");
    p.secret = "0".into();
    v.put(&s, RequestId(random(&OsEntropy).unwrap()), item, None, &p).unwrap();
    drop(v);
    let db = rusqlite::Connection::open(&path).unwrap();
    let (bootstrap, head): (Vec<u8>, Vec<u8>) =
        db.query_row("SELECT bootstrap, head FROM vault", [], |r| Ok((r.get(0)?, r.get(1)?))).unwrap();
    let mut q = db.prepare("SELECT digest, envelope FROM objects").unwrap();
    let objects = q
        .query_map([], |r| Ok((Digest(r.get::<_, Vec<u8>>(0)?.try_into().unwrap()), r.get(1)?)))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    let disk = Disk { bootstrap, head: Digest(head.try_into().unwrap()), objects };
    let first = State { parent: None, value: Some(0), code: Arc::new(code.to_string()) };
    World { record: [(disk.head, first)].into(), past: vec![disk.clone()], disk, note: note.get(), older: note.get(), item, next: 1 }
}

#[test]
fn every_order_of_crashes_and_replacements_is_safe() {
    // One worker per first event. Nothing can be put back yet, so there are only these nine.
    let begin = start();
    let workers: Vec<_> = (0..FAULTS.len() + 2 + DELETIONS.len())
        .map(|first| {
            let begin = begin.clone();
            std::thread::spawn(move || {
                let (mut w, mut seen) = (begin, 0);
                match first {
                    5 => w.change_code(Fault::None),
                    6 => w.change_code(Fault::CrashAfter),
                    f @ 7.. => w.delete(DELETIONS[f - 7]),
                    f => w.write(FAULTS[f]),
                }
                w.explore(DEPTH - 1, &mut seen);
                seen
            })
        })
        .collect();
    let seen: u64 = workers.into_iter().map(|w| w.join().unwrap()).sum();
    println!("explored {seen} states to depth {DEPTH}");
    assert!(seen > 10_000);
}

// ------------------------------------------------------------------ replacing every key

/// Where a replacement can be stopped. Steps: 1 announce, 2 swap the database, 3 confirm.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Stop {
    Never,
    /// The announcement fails, without or with having taken effect.
    Announce,
    AnnounceButSaved,
    /// The swap fails cleanly, and the announcement can or cannot be withdrawn.
    SwapCleanly,
    Swap,
    SwapButDone,
    Confirm,
    ConfirmButSaved,
}
const STOPS: [Stop; 8] = [
    Stop::Never, Stop::Announce, Stop::AnnounceButSaved, Stop::SwapCleanly, Stop::Swap, Stop::SwapButDone, Stop::Confirm, Stop::ConfirmButSaved,
];

/// Obeys a `Stop`, armed only once the vault is open, and counts saves from there.
struct Stopping {
    note: Rc<Cell<Checkpoint>>,
    stop: Stop,
    saves: Rc<Cell<u32>>,
    last: Rc<Cell<Option<Successor>>>,
}
impl CheckpointStore for Stopping {
    fn load(&self) -> Result<Option<Checkpoint>> {
        Ok(Some(self.note.get()))
    }
    fn save(&mut self, c: &Checkpoint) -> Result<()> {
        self.saves.set(self.saves.get() + 1);
        if c.next.is_some() {
            self.last.set(c.next);
        }
        let (fails, applies) = match (self.stop, self.saves.get()) {
            (Stop::Announce, 1) | (Stop::Swap | Stop::Confirm, 2) => (true, false),
            (Stop::AnnounceButSaved, 1) | (Stop::ConfirmButSaved, 2) => (true, true),
            _ => (false, true),
        };
        if applies {
            self.note.set(*c);
        }
        if fails { Err(VaultError::Storage) } else { Ok(()) }
    }
}

/// One complete database that existed, with what the owner knows about it.
#[derive(Clone)]
struct Known {
    disk: Disk,
    code: Arc<String>,
    value: u32,
    /// How many replacements led to it.
    age: u32,
}

#[derive(Clone)]
struct Life {
    now: Known,
    note: Checkpoint,
    item: ItemId,
    past: Vec<Known>,
    /// The attacker has swapped the database since the owner last opened it.
    tampered: bool,
    /// What the owner was told is finished: never to be undone, whatever the attacker does.
    promised: (u32, u32),
    next: u32,
}

type Opened = (Vault<Mem, Note>, vault_protocol::Session, Rc<RefCell<Disk>>, Rc<Cell<Checkpoint>>);

impl Life {
    /// Opens in a fresh process. Judged only by what the owner was promised, not by the checkpoint.
    fn open(&mut self) -> Option<Opened> {
        let (disk, note) = (Rc::new(RefCell::new(self.now.disk.clone())), Rc::new(Cell::new(self.note)));
        let mut v = Vault::new(Mem(disk.clone(), Fault::None), Note(note.clone(), Fault::None), Box::new(OsEntropy)).unwrap();
        let code = Key::from_code(&self.now.code).unwrap();
        match v.unlock(Credential::Recovery(&code)) {
            Err(e) => {
                assert!(self.tampered, "crashes alone must never lock the owner out: {e}");
                assert!(note.get() == self.note, "a refused database must not move the checkpoint");
                None
            }
            Ok(s) => {
                assert!(v.read(&s, self.item).unwrap().1.secret == self.now.value.to_string());
                let (age, value) = self.promised;
                assert!(self.now.age >= age, "a finished replacement was undone");
                assert!(self.now.value >= value, "a confirmed save was lost");
                self.note = note.get();
                if v.status(&s).unwrap() != Status::Interrupted {
                    self.tampered = false;
                    self.promised = (self.now.age, self.now.value);
                }
                Some((v, s, disk, note))
            }
        }
    }

    /// Saves a new value; first cancels an interrupted replacement if there is one.
    fn write(&mut self) {
        let Some((mut v, s, disk, note)) = self.open() else { return };
        let mut p = ItemPayload::new(ItemKind::Note, "dummy");
        p.secret = self.next.to_string();
        let (base, _) = v.read(&s, self.item).unwrap();
        let request = RequestId(random(&OsEntropy).unwrap());
        if v.status(&s).unwrap() == Status::Interrupted {
            assert_eq!(v.put(&s, request, self.item, Some(base), &p), Err(VaultError::RotationInterrupted));
            assert!(note.get() == self.note, "only the owner may withdraw a replacement");
            v.cancel_rotation(&s).unwrap();
        }
        assert!(v.put(&s, request, self.item, Some(base), &p).unwrap().anchored);
        (self.now.value, self.next) = (self.next, self.next + 1);
        self.now.disk = disk.borrow().clone();
        self.note = note.get();
        self.promised = (self.now.age, self.now.value);
        self.tampered = false;
        self.past.push(self.now.clone());
    }

    fn rotate(&mut self, stop: Stop) {
        let Some((v, s, disk, note)) = self.open() else { return };
        let warned = v.status(&s).unwrap() == Status::Interrupted;
        drop((v, s));
        let fault = match stop {
            Stop::Swap | Stop::SwapCleanly => Fault::CrashBefore,
            Stop::SwapButDone => Fault::LostAnswer,
            _ => Fault::None,
        };
        let (saves, last) = (Rc::new(Cell::new(0)), Rc::new(Cell::new(None)));
        let c = Stopping { note: note.clone(), stop, saves: saves.clone(), last: last.clone() };
        let mut v = Vault::new(Mem(disk.clone(), fault), c, Box::new(OsEntropy)).unwrap();
        let old = Key::from_code(&self.now.code).unwrap();
        let s = v.unlock(Credential::Recovery(&old)).unwrap();
        assert_eq!(saves.get(), 0);
        let (new, code) = v.prepare_rotation(&s, Credential::Recovery(&old)).unwrap();
        let r = v.rotate(&s, new, &Key::from_code(&code).unwrap(), format!("dummy {}", self.next).as_bytes());
        self.next += 1;
        let want = match stop {
            Stop::Never => Ok(true),
            Stop::Announce | Stop::AnnounceButSaved => Err(VaultError::Storage),
            Stop::Swap | Stop::SwapCleanly => Err(VaultError::NotCommitted),
            Stop::SwapButDone => Err(VaultError::Indeterminate),
            Stop::Confirm | Stop::ConfirmButSaved => Ok(false),
        };
        assert_eq!(r, want);
        assert_eq!(v.items(&s), Err(VaultError::SessionExpired), "always locked afterwards");
        let changed = disk.borrow().head != self.now.disk.head;
        assert_eq!(changed, matches!(stop, Stop::Never | Stop::SwapButDone | Stop::Confirm | Stop::ConfirmButSaved));
        self.note = note.get();
        if changed {
            assert!(disk.borrow().head == last.get().unwrap().head);
            let disk = disk.borrow().clone();
            self.now = Known { disk, code: Arc::new(code.to_string()), age: self.now.age + 1, ..self.now.clone() };
            self.past.push(self.now.clone());
        }
        if r == Ok(true) {
            self.promised = (self.now.age, self.now.value);
        }
        if stop == Stop::SwapCleanly {
            assert_eq!(self.note.next.is_some(), warned, "a failed retry must not silence an earlier warning");
        }
    }

    /// The `i`th thing that can happen next.
    fn event(&self, i: usize) -> Option<Self> {
        let mut w = self.clone();
        match i {
            0 => w.write(),
            i if i <= STOPS.len() => w.rotate(STOPS[i - 1]),
            i => {
                let old = self.past.iter().filter(|k| k.disk.head != self.now.disk.head).nth(i - 1 - STOPS.len())?;
                (w.now, w.tampered) = (old.clone(), true);
            }
        }
        Some(w)
    }

    fn explore(&self, left: usize, seen: &mut u64) {
        *seen += 1;
        if left == 0 {
            self.clone().open();
            return;
        }
        (0..).map_while(|i| self.event(i)).for_each(|w| w.explore(left - 1, seen));
    }
}

#[test]
fn replacing_the_keys_is_safe_wherever_it_stops() {
    // Each replacement runs the slow password step three times. VLT_ROTATE_DEPTH=3 takes many minutes.
    let depth: usize = std::env::var("VLT_ROTATE_DEPTH").map_or(2, |d| d.parse().unwrap());
    // Split by the first two events, so that no worker waits for a much slower one.
    let jobs = STOPS.len() * (STOPS.len() + 6);
    let next = std::sync::atomic::AtomicUsize::new(0);
    let w = start();
    let code = w.record[&w.disk.head].code.clone();
    let now = Known { disk: w.disk, code, value: 0, age: 0 };
    let mut begin =
        Life { past: vec![now.clone()], now, note: w.note, item: w.item, tampered: false, promised: (0, 0), next: 1 };
    begin.write();
    let seen: u64 = std::thread::scope(|scope| {
        let work = || {
            let mut seen = 0;
            loop {
                let job = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if job >= jobs {
                    return seen;
                }
                let mut life = begin.clone();
                life.rotate(STOPS[job % STOPS.len()]);
                assert!(life.event(STOPS.len() + 6).is_none(), "every second event has a job");
                if let Some(second) = life.event(job / STOPS.len()) {
                    second.explore(depth - 1, &mut seen);
                }
            }
        };
        let workers: Vec<_> = (0..10).map(|_| scope.spawn(work)).collect();
        workers.into_iter().map(|w| w.join().unwrap()).sum()
    });
    println!("explored {seen} states around replacing the keys");
    assert!(seen > 700);
}

/// The old vault is given up only after the new one was read back in full.
#[test]
fn a_badly_written_new_vault_never_replaces_the_old_one() {
    fn nth(d: &Disk, longest: bool) -> Digest {
        // Longest first: the item's version or the manifest; shortest: the item's key.
        let pick = |(k, v): (&Digest, &Vec<u8>)| (v.len(), *k);
        let all = d.objects.iter().map(pick);
        (if longest { all.max() } else { all.min() }).unwrap().1
    }
    fn version(d: &Disk) -> Digest {
        *d.objects.iter().find(|(k, v)| **k != d.head && v.len() > 1024).unwrap().0
    }
    type Damage = (&'static str, fn(&mut Disk));
    let damages: [Damage; 8] = [
        ("item key changed", |d| *d.objects.get_mut(&nth(d, false)).unwrap().last_mut().unwrap() ^= 1),
        ("item key missing", |d| drop(d.objects.remove(&nth(d, false)))),
        ("version changed", |d| *d.objects.get_mut(&version(d)).unwrap().last_mut().unwrap() ^= 1),
        ("version missing", |d| drop(d.objects.remove(&version(d)))),
        ("manifest changed", |d| *d.objects.get_mut(&{ d.head }).unwrap().last_mut().unwrap() ^= 1),
        ("bootstrap changed", |d| *d.bootstrap.last_mut().unwrap() ^= 1),
        ("bootstrap missing", |d| d.bootstrap.clear()),
        ("wrong head", |d| d.head = version(d)),
    ];
    let w = start();
    let code = Key::from_code(&w.record[&w.disk.head].code).unwrap();
    for (what, damage) in damages {
        let (disk, note) = (Rc::new(RefCell::new(w.disk.clone())), Rc::new(Cell::new(w.note)));
        let mut v = Vault::new(Mem(disk.clone(), Fault::None), Note(note.clone(), Fault::None), Box::new(OsEntropy)).unwrap();
        let s = v.unlock(Credential::Recovery(&code)).unwrap();
        let (new, typed) = v.prepare_rotation(&s, Credential::Recovery(&code)).unwrap();
        DAMAGE.set(Some(damage));
        let r = v.rotate(&s, new, &Key::from_code(&typed).unwrap(), b"another dummy");
        DAMAGE.set(None);
        assert!(r.is_err(), "{what}: {r:?}");
        assert!(disk.borrow().head == w.disk.head && note.get() == w.note, "{what}: nothing may have been announced");
        assert!(v.read(&s, w.item).is_ok(), "{what}: the old vault stays open and usable");
    }
}
