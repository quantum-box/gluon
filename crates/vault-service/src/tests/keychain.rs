//! A keychain that fails at every call of every step.

use super::*;
use std::sync::atomic::AtomicUsize;
use vault_platform::Keychain;

const NOT_FOUND: i32 = -25300;
/// `errSecInteractionNotAllowed`, as before the first login after a restart. vault-platform tests the others.
const NOT_NOW: i32 = -25308;

#[derive(Clone, Copy, PartialEq, Debug)]
enum Trouble {
    /// An error, and nothing happened.
    Refused,
    /// An error, but the change was made.
    Applied,
    /// Success, but nothing was changed.
    Lost,
    /// Claims that a note is not there.
    Missing,
}
const TROUBLES: [Trouble; 4] = [Trouble::Refused, Trouble::Applied, Trouble::Lost, Trouble::Missing];

#[derive(Clone, Copy, Debug)]
struct Fault {
    trouble: Trouble,
    /// How many calls work first.
    after: usize,
    lasting: bool,
}

#[derive(Default)]
struct State {
    notes: HashMap<String, Vec<u8>>,
    calls: usize,
    fault: Option<Fault>,
}

#[derive(Clone, Default)]
struct Memory(Arc<Mutex<State>>);

impl Memory {
    fn with(notes: HashMap<String, Vec<u8>>) -> Self {
        Self(Arc::new(Mutex::new(State { notes, ..State::default() })))
    }
    fn arm(&self, fault: Fault) {
        let mut s = guard(&self.0);
        (s.calls, s.fault) = (0, Some(fault));
    }
    /// Whether the fault was ever met.
    fn disarm(&self) -> bool {
        let mut s = guard(&self.0);
        s.fault.take().is_some_and(|f| s.calls > f.after)
    }
    fn notes(&self) -> HashMap<String, Vec<u8>> {
        guard(&self.0).notes.clone()
    }
    fn next(&self) -> (MutexGuard<'_, State>, Option<Trouble>) {
        let mut s = guard(&self.0);
        let n = s.calls;
        s.calls += 1;
        let now = s.fault.filter(|f| n == f.after || n > f.after && f.lasting).map(|f| f.trouble);
        (s, now)
    }
    fn write(&self, name: &str, note: &[u8], must_exist: bool) -> Result<(), i32> {
        let (mut s, trouble) = self.next();
        match trouble {
            Some(Trouble::Refused) => return Err(NOT_NOW),
            Some(Trouble::Lost) => return Ok(()),
            Some(Trouble::Missing) => return Err(NOT_FOUND),
            Some(Trouble::Applied) | None => {}
        }
        if must_exist && !s.notes.contains_key(name) {
            return Err(NOT_FOUND);
        }
        s.notes.insert(name.into(), note.into());
        if trouble.is_some() { Err(NOT_NOW) } else { Ok(()) }
    }
}

impl Keychain for Memory {
    fn read(&self, name: &str) -> Result<Vec<u8>, i32> {
        let (s, trouble) = self.next();
        match trouble {
            Some(Trouble::Refused | Trouble::Applied) => Err(NOT_NOW),
            Some(Trouble::Missing) => Err(NOT_FOUND),
            Some(Trouble::Lost) | None => s.notes.get(name).cloned().ok_or(NOT_FOUND),
        }
    }
    fn update(&self, name: &str, note: &[u8]) -> Result<(), i32> {
        self.write(name, note, true)
    }
    fn add(&self, name: &str, note: &[u8]) -> Result<(), i32> {
        self.write(name, note, false)
    }
}

fn copy(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for f in std::fs::read_dir(from).unwrap() {
        let f = f.unwrap();
        let to = to.join(f.file_name());
        if f.file_type().unwrap().is_dir() { copy(&f.path(), &to) } else { _ = std::fs::copy(f.path(), to).unwrap() }
    }
}

/// A vault on disk with its notes, to start each trial from.
struct Start {
    dir: tempfile::TempDir,
    notes: HashMap<String, Vec<u8>>,
    /// Too old to be accepted.
    old: Vec<u8>,
}

struct Kept {
    bed: Bed,
    keychain: Memory,
}

impl Kept {
    fn new(from: Option<&Path>, notes: HashMap<String, Vec<u8>>) -> Self {
        let dir = tempfile::tempdir().unwrap();
        if let Some(from) = from {
            copy(from, dir.path());
        }
        Self { bed: Bed { dir, service: Arc::default(), handle: 0 }, keychain: Memory::with(notes) }
    }

    fn open(&mut self) -> Outcome<u64> {
        let b = self.bed.service.start(self.bed.folder().into(), Box::new(KeychainRegistry::with(self.keychain.clone())))?;
        let mut r = Request::new(&b)?;
        r.tuple(2)?;
        self.bed.handle = r.u64()?;
        r.u64()
    }

    fn database(&self) -> PathBuf {
        let current = String::from_utf8(self.keychain.notes()["current"].clone()).unwrap();
        PathBuf::from(self.bed.folder()).join("vaults").join(current).join("vault.db")
    }

    fn create(&self, over: u64, password: &str) -> Outcome<()> {
        self.bed.call(Op::Create, |w| _ = w.array(2).text(password).u64(over)).map(|_| ())
    }

    fn items(&self, s: u64) -> u64 {
        let b = self.bed.call(Op::State, |w| _ = w.array(1).u64(s)).unwrap();
        let mut r = Reader::new(&b, 64).unwrap();
        r.array(5).unwrap();
        [r.u64(), r.u64(), r.u64()][2].unwrap()
    }
}

fn a_used_vault() -> Start {
    let mut k = Kept::new(None, HashMap::new());
    assert_eq!(k.open(), Ok(0));
    k.create(0, PASSWORD).unwrap();
    let s = k.bed.unlock();
    k.bed.add(s, [1; 16], [Some("t"), None, Some("kept"), None, None]).unwrap();
    k.bed.close();
    let old = std::fs::read(k.database()).unwrap();
    k.open().unwrap();
    let s = k.bed.unlock();
    for n in 2..8 {
        k.bed.add(s, [n; 16], [Some("t"), None, Some("kept"), None, None]).unwrap();
    }
    k.bed.backup(s);
    k.bed.close();
    Start { notes: k.keychain.notes(), dir: k.bed.dir, old }
}
const ITEMS: u64 = 7;

#[derive(Clone, Copy, PartialEq, Debug)]
enum Step {
    Open,
    Unlock,
    Save,
    StartOver,
    Restore,
    Rescue,
    Rotate,
    CancelRotation,
    ConfirmRecovery,
}
const STEPS: [Step; 9] = [
    Step::Open, Step::Unlock, Step::Save, Step::StartOver, Step::Restore, Step::Rescue, Step::Rotate, Step::CancelRotation, Step::ConfirmRecovery,
];

fn in_use(k: &Kept) -> PlaceId {
    PlaceId::from_name(std::str::from_utf8(&k.keychain.notes()["current"]).unwrap()).unwrap()
}

/// Returns false once the step ends before the fault is met.
fn trial(start: &Start, step: Step, fault: Fault) -> bool {
    let why = format!("{step:?} {fault:?}");
    let mut k = Kept::new(Some(start.dir.path()), start.notes.clone());
    if step == Step::Rescue {
        let place = in_use(&k).to_string();
        guard(&k.keychain.0).notes.remove(&place);
    }
    if step != Step::Open {
        k.open().unwrap();
    }
    let place = in_use(&k).0;
    let session = match step {
        Step::Save | Step::Rotate | Step::CancelRotation | Step::ConfirmRecovery => k.bed.unlock(),
        Step::Rescue => k.bed.examine(&place, PASSWORD).unwrap().0,
        _ => 0,
    };
    let prepared = |op| k.bed.text(op, |w| _ = w.array(3).u64(session).u64(1).text(PASSWORD)).unwrap();
    let rotate = |code: &str| k.bed.call(Op::Rotate, |w| _ = w.array(3).u64(session).text(code).text(OTHER)).map(|_| ());
    let mut session = session;
    let code = match step {
        Step::Rotate => prepared(Op::PrepareRotation),
        Step::ConfirmRecovery => prepared(Op::PrepareRecovery),
        Step::CancelRotation => {
            // Announced, and stopped there.
            let code = prepared(Op::PrepareRotation);
            k.keychain.arm(Fault { trouble: Trouble::Applied, after: 0, lasting: false });
            assert_eq!(rotate(&code), Err(Code::CheckpointUnavailable));
            k.keychain.disarm();
            session = k.bed.unlock();
            String::new()
        }
        _ => String::new(),
    };
    let file = k.bed.dir.path().join("backup").to_str().unwrap().to_owned();
    k.keychain.arm(fault);
    let done = match step {
        Step::Open => k.open().map(|_| ()),
        Step::Unlock => k.bed.unlock_with(1, PASSWORD).map(|_| ()),
        Step::Save => k.bed.add(session, [9; 16], [Some("new"), None, None, None, None]).map(|_| ()),
        Step::StartOver => k.create(1, OTHER),
        Step::Restore => k.bed.restore(&file, 1),
        Step::Rescue => k.bed.rescue(&place, PASSWORD),
        Step::Rotate => rotate(&code),
        Step::CancelRotation => k.bed.call(Op::CancelRotation, |w| _ = w.array(1).u64(session)).map(|_| ()),
        Step::ConfirmRecovery => k.bed.call(Op::ConfirmRecovery, |w| _ = w.array(2).u64(session).text(&code)).map(|_| ()),
    };
    let met = k.keychain.disarm();
    if fault.trouble != Trouble::Missing {
        assert!(matches!(done, Ok(()) | Err(Code::CheckpointUnavailable)), "{why}: {done:?}");
        if step == Step::Unlock {
            k.bed.unlock_with(1, PASSWORD).expect(&why);
        }
    }
    if matches!(step, Step::Save | Step::ConfirmRecovery) {
        assert_eq!(done, Ok(()), "{why}: already saved, so it must not look like a failure");
    }
    if k.bed.handle != 0 {
        k.bed.close();
    }

    // The keychain works again. Whatever happened, a vault must be there, whole, and no older.
    let situation = k.open().expect(&why);
    if step == Step::Rescue && done.is_err() && in_use(&k).0 == place {
        assert_eq!(situation, 2, "{why}");
        assert_eq!(k.bed.examine(&place, PASSWORD).expect(&why).0, ITEMS, "{why}");
        return met;
    }
    assert_eq!(situation, 1, "{why}");
    assert_eq!(k.create(0, OTHER), Err(Code::AlreadyExists), "{why}");
    let replaces = matches!(step, Step::StartOver | Step::Restore | Step::Rescue | Step::Rotate);
    let s = match k.bed.unlock_with(1, PASSWORD) {
        Ok(s) => {
            assert!(!(replaces && done.is_ok()), "{why}: said to be replaced");
            assert_eq!(k.items(s), ITEMS + u64::from(step == Step::Save), "{why}");
            s
        }
        Err(e) => {
            assert!(replaces && e == Code::UnlockFailed, "{why}: {e:?}");
            let s = k.bed.unlock_with(1, OTHER).expect(&why);
            assert_eq!(k.items(s), if step == Step::StartOver { 0 } else { ITEMS }, "{why}");
            s
        }
    };
    assert!(s != 0);
    k.bed.close();
    std::fs::write(k.database(), &start.old).unwrap();
    assert_eq!(k.open(), Ok(1), "{why}");
    let old = k.bed.unlock_with(1, PASSWORD);
    assert!(matches!(old, Err(Code::RollbackRejected | Code::IntegrityFailure)), "{why}: accepted an old state");
    met
}

/// The first vault: nothing may be lost here either, not even one that was only just finished.
fn first_vault(fault: Fault) -> bool {
    let why = format!("first vault {fault:?}");
    let mut k = Kept::new(None, HashMap::new());
    k.open().unwrap();
    k.keychain.arm(fault);
    let done = k.create(0, PASSWORD);
    let met = k.keychain.disarm();
    assert!(matches!(done, Ok(()) | Err(Code::CheckpointUnavailable)), "{why}: {done:?}");
    k.bed.close();
    let situation = k.open().unwrap();
    let vaults = PathBuf::from(k.bed.folder()).join("vaults");
    let left = std::fs::read_dir(vaults).map_or(0, |d| d.filter(|f| f.as_ref().unwrap().path().join("vault.db").exists()).count());
    if fault.trouble == Trouble::Missing && situation == 2 && left == 0 {
        // Named, then said not to be: the new vault was given up while still empty.
        k.create(1, PASSWORD).expect(&why);
        return met;
    }
    assert_eq!(situation == 0, left == 0, "{why}");
    match situation {
        0 => assert!(done.is_err() && k.create(0, PASSWORD).is_ok(), "{why}"),
        1 => _ = k.bed.unlock(),
        _ => {
            assert!(done.is_err(), "{why}");
            let place = k.bed.rescuable()[0].0.clone();
            k.bed.examine(&place, PASSWORD).expect(&why);
        }
    }
    met
}

#[test]
fn a_keychain_that_fails_anywhere_costs_nothing() {
    let start = a_used_vault();
    let mut lanes = Vec::new();
    for step in STEPS.map(Some).into_iter().chain([None]) {
        lanes.extend(TROUBLES.map(|t| (step, t, false)));
        lanes.extend([Trouble::Refused, Trouble::Missing].map(|t| (step, t, true)));
    }
    let (next, met) = (AtomicUsize::new(0), AtomicUsize::new(0));
    std::thread::scope(|t| {
        for _ in 0..std::thread::available_parallelism().map_or(2, |n| n.get()) {
            t.spawn(|| {
                while let Some(&(step, trouble, lasting)) = lanes.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let mut after = 0;
                    loop {
                        let fault = Fault { trouble, after, lasting };
                        if !step.map_or_else(|| first_vault(fault), |step| trial(&start, step, fault)) {
                            break;
                        }
                        after += 1;
                        met.fetch_add(1, Ordering::Relaxed);
                        assert!(after < 100);
                    }
                    assert!(after > 0, "{step:?} never uses the keychain");
                }
            });
        }
    });
    println!("{} faults", met.into_inner());
}

#[test]
fn an_unavailable_keychain_opens_no_way_around_the_checks() {
    let start = a_used_vault();
    let mut k = Kept::new(Some(start.dir.path()), start.notes.clone());
    let always = Fault { trouble: Trouble::Refused, after: 0, lasting: true };
    k.keychain.arm(always);
    assert_eq!(k.open(), Err(Code::CheckpointUnavailable));
    assert!(guard(&k.bed.service.slots).is_empty(), "no handle to do anything with");
    k.keychain.disarm();
    k.open().unwrap();
    let place = in_use(&k).0;
    let file = k.bed.dir.path().join("backup").to_str().unwrap().to_owned();
    // Lets go of the vault, so that every step has to ask the keychain again.
    k.keychain.arm(always);
    let all = |k: &Kept| {
        [
            k.create(0, OTHER).err(),
            k.create(1, OTHER).err(),
            k.bed.restore(&file, 0).err(),
            k.bed.restore(&file, 1).err(),
            k.bed.unlock_with(1, PASSWORD).err(),
            k.bed.examine(&place, PASSWORD).err(),
            k.bed.call(Op::ListRescuable, |w| _ = w.array(0)).err(),
            k.bed.call(Op::VerifyBackup, |w| _ = w.array(3).text(&file).u64(1).text(PASSWORD)).err(),
        ]
    };
    assert_eq!(all(&k), [Some(Code::CheckpointUnavailable); 8]);
    k.keychain.disarm();
    assert_eq!(k.bed.examine(&place, PASSWORD), Err(Code::AlreadyExists), "it was never refused");
    assert_eq!(k.bed.restore(&file, 0), Err(Code::AlreadyExists), "it was never refused");
    k.bed.unlock();
}

#[test]
fn a_lost_save_is_noticed_and_stops_further_ones() {
    let start = a_used_vault();
    let mut k = Kept::new(Some(start.dir.path()), start.notes.clone());
    k.open().unwrap();
    let s = k.bed.unlock();
    let add = |n: u8| {
        let b = k.bed.call(Op::Add, |w| {
            w.array(4).u64(s).bytes(&[n; 16]).u64(1);
            simple(w, [Some("x"), None, None, None, None]);
        })?;
        Ok::<_, Code>(b.last() == Some(&1))
    };
    k.keychain.arm(Fault { trouble: Trouble::Lost, after: 0, lasting: true });
    assert_eq!(add(20), Ok(false));
    assert_eq!(add(21), Err(Code::AnchorPending));
    k.keychain.disarm();
    assert_eq!(add(21), Ok(true));
}

#[test]
fn an_old_vault_with_an_empty_keychain_is_refused() {
    let start = a_used_vault();
    let mut k = Kept::new(Some(start.dir.path()), start.notes.clone());
    std::fs::write(k.database(), &start.old).unwrap();
    k.keychain = Memory::default();
    assert_eq!(k.open(), Ok(2));
    assert_eq!(k.bed.unlock_with(1, PASSWORD), Err(Code::AnchorMissing));
    assert_eq!(k.create(0, OTHER), Err(Code::AlreadyExists));
    assert!(k.keychain.notes().is_empty(), "looking must not vouch for it");
}
