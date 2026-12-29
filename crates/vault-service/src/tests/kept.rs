//! Backups without the owner: which are made, which go, and what a lock does to them.

use super::*;
use crate::kept::{Old, old_ones};

impl Bed {
    fn aside(&self) -> PathBuf {
        let folder = self.dir.path().join("aside");
        std::fs::create_dir_all(&folder).unwrap();
        folder
    }
    /// Whether one was made, and how many items it holds.
    fn keep_in(&self, folder: &Path, s: u64, time: &str, days: u64, old_may_go: bool, before: &[&Path]) -> Outcome<(bool, u64)> {
        self.keep_and_tell(folder, s, time, days, old_may_go, before).map(|(made, items, _)| (made, items))
    }
    /// Also what is left from before a replacement of the keys, in the folder and in each one of before.
    fn keep_and_tell(&self, folder: &Path, s: u64, time: &str, days: u64, old_may_go: bool, before: &[&Path]) -> Outcome<(bool, u64, Vec<u64>)> {
        let b = self.call(Op::KeepBackup, |w| {
            w.array(6).u64(s).text(folder.to_str().unwrap()).text(time).u64(days).u64(old_may_go.into()).array(before.len());
            for f in before {
                w.text(f.to_str().unwrap());
            }
        })?;
        let mut r = Request::new(&b)?;
        r.tuple(3)?;
        let (made, items) = (r.u64()? == 1, r.u64()?);
        let old = (0..r.array(100)?).map(|_| r.u64()).collect::<Outcome<_>>()?;
        r.end()?;
        Ok((made, items, old))
    }
    fn keep(&self, s: u64, time: &str) -> Outcome<(bool, u64)> {
        self.keep_in(&self.aside(), s, time, 3, false, &[])
    }
    fn change(&self, s: u64, n: u8) {
        self.add(s, [n; 16], [Some("t"), None, Some("v"), None, None]).unwrap();
    }
    fn verify(&self, file: &Path, password: &str) -> Outcome<()> {
        self.call(Op::VerifyBackup, |w| _ = w.array(3).text(file.to_str().unwrap()).u64(1).text(password)).map(|_| ())
    }
    fn rotate(&self, s: u64) {
        let code = self.text(Op::PrepareRotation, |w| _ = w.array(3).u64(s).u64(1).text(PASSWORD)).unwrap();
        self.call(Op::Rotate, |w| _ = w.array(3).u64(s).text(&code).text(OTHER)).unwrap();
    }
}

fn names(folder: &Path) -> Vec<String> {
    let mut all: Vec<String> = std::fs::read_dir(folder).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    all.sort();
    all
}
fn times(folder: &Path) -> Vec<String> {
    names(folder).iter().filter_map(|n| Some(n.strip_prefix("Gluon-auto-")?.get(..15)?.into())).collect()
}
fn only(folder: &Path) -> PathBuf {
    let all = names(folder);
    assert_eq!(all.len(), 1, "{all:?}");
    folder.join(&all[0])
}

fn allow(folder: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(folder, std::fs::Permissions::from_mode(mode)).unwrap();
}

#[test]
fn a_backup_is_made_without_the_password_and_opens_with_it() {
    let bed = Bed::new();
    let s = bed.unlock();
    bed.change(s, 1);
    assert_eq!(bed.keep(s, "20270101-080000"), Ok((true, 1)));
    let file = only(&bed.aside());
    bed.verify(&file, PASSWORD).unwrap();
    assert_eq!(bed.verify(&file, OTHER), Err(Code::UnlockFailed));
    // Nothing new: the one that is there is read again instead.
    assert_eq!(bed.keep(s, "20270102-080000"), Ok((false, 1)));
    assert_eq!(only(&bed.aside()), file);
    // Unless it no longer can be. The first damage is where only the password would notice it, which nobody
    // has typed: the end of the second part.
    fn length(b: &[u8], at: usize) -> usize {
        u32::from_be_bytes(b[at..at + 4].try_into().unwrap()) as usize
    }
    let damages: [fn(&mut Vec<u8>); 3] = [
        |b| {
            let second = 4 + length(b, 0);
            let end = second + 4 + length(b, second);
            b[end - 1] ^= 1;
        },
        |b| *b.last_mut().unwrap() ^= 1,
        |b| b.push(0),
    ];
    let mut file = file;
    for (n, damage) in damages.iter().enumerate() {
        let mut bytes = std::fs::read(&file).unwrap();
        damage(&mut bytes);
        std::fs::write(&file, bytes).unwrap();
        assert!(bed.verify(&file, PASSWORD).is_err(), "{n}");
        assert_eq!(bed.keep(s, &format!("20270102-08000{n}")), Ok((true, 1)), "{n}");
        file = only(&bed.aside());
        bed.verify(&file, PASSWORD).unwrap();
    }
    bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
    bed.restore(file.to_str().unwrap(), 1).unwrap();
}

#[test]
fn the_latest_of_each_day_stays_for_so_many_days() {
    let bed = Bed::new();
    let s = bed.unlock();
    let steps = ["20270101-080000", "20270101-090000", "20270103-080000", "20270104-080000", "20270104-100000", "20270105-080000"];
    for (n, time) in steps.iter().enumerate() {
        bed.change(s, n as u8 + 1);
        assert_eq!(bed.keep(s, time), Ok((true, n as u64 + 1)));
    }
    assert_eq!(times(&bed.aside()), ["20270103-080000", "20270104-100000", "20270105-080000"]);
    // The clock was wrong once. The one just made stays, although others seem to be later.
    for (n, time) in ["20200101-080000", "20200102-080000"].iter().enumerate() {
        bed.change(s, n as u8 + 10);
        assert!(bed.keep(s, time).unwrap().0);
        assert!(times(&bed.aside()).contains(&time.to_string()));
        assert_eq!(times(&bed.aside()).len(), 3);
    }
}

#[test]
fn only_files_made_here_for_this_vault_are_ever_deleted() {
    let (bed, other) = (Bed::new(), Bed::new());
    let folder = bed.aside();
    let (s, t) = (bed.unlock(), other.unlock());
    other.keep_in(&folder, t, "20260101-080000", 1, true, &[]).unwrap();
    bed.change(s, 1);
    bed.keep(s, "20260102-080000").unwrap();
    let mine = names(&folder).into_iter().find(|n| n.contains("20260102")).unwrap();
    let renamed = "Gluon-2026.gluonbackup".to_owned();
    std::fs::copy(folder.join(&mine), folder.join(&renamed)).unwrap();
    let (damaged, link, dir) = (mine.replace("0102-", "0103-"), mine.replace("0102-", "0104-"), mine.replace("0102-", "0105-"));
    std::fs::write(folder.join(&damaged), "something else").unwrap();
    std::os::unix::fs::symlink(folder.join(&renamed), folder.join(&link)).unwrap();
    std::fs::create_dir(folder.join(&dir)).unwrap();
    std::fs::write(folder.join("notes.txt"), "mine").unwrap();
    let mut want: Vec<_> = names(&folder).into_iter().filter(|n| *n != mine).collect();
    bed.change(s, 2);
    bed.keep_in(&folder, s, "20270101-080000", 1, true, &[]).unwrap();
    want.push(mine.replace("20260102-", "20270101-"));
    want.sort();
    assert_eq!(names(&folder), want);
}

#[test]
fn after_a_replacement_the_old_ones_go_once_a_new_one_is_good() {
    let bed = Bed::new();
    let s = bed.unlock();
    bed.change(s, 1);
    let (now, once) = (bed.aside(), bed.dir.path().join("once"));
    std::fs::create_dir(&once).unwrap();
    bed.keep_in(&once, s, "20270101-080000", 3, false, &[]).unwrap();
    bed.keep(s, "20270102-080000").unwrap();
    let old = only(&now);
    bed.rotate(s);
    bed.verify(&old, PASSWORD).unwrap();

    let s = bed.unlock_with(1, OTHER).unwrap();
    // Nobody has shown yet that the new password works.
    assert_eq!(bed.keep_and_tell(&now, s, "20270103-080000", 3, false, &[&once]), Ok((true, 1, vec![1, 2])));
    assert_eq!((names(&now).len(), names(&once).len()), (2, 1));
    // One that failed takes nothing away.
    assert_eq!(bed.keep_in(&bed.dir.path().join("gone"), s, "20270104-080000", 3, true, &[&now, &once]), Err(Code::NotFound));
    assert_eq!((names(&now).len(), names(&once).len()), (2, 1));
    // Those that cannot go are told of: a disk that was pulled out, and one that nobody may write to.
    let (gone, away) = (bed.dir.path().join("gone"), bed.dir.path().join("away"));
    std::fs::rename(&once, &away).unwrap();
    std::fs::create_dir(&once).unwrap();
    std::fs::rename(away.join(&names(&away)[0]), once.join(&names(&away)[0])).unwrap();
    allow(&once, 0o500);
    assert_eq!(bed.keep_and_tell(&now, s, "20270104-080000", 3, true, &[&gone, &once, &away, &now]), Ok((false, 1, vec![0, 2, 1, 0, 0])));
    allow(&once, 0o700);
    // A crash can leave one that is whole, and only lacks its last name.
    let unfinished = |folder: &Path| folder.join(old.with_extension("gluonbackup.vlt-partial").file_name().unwrap());
    for folder in [&now, &once] {
        std::fs::copy(once.join(&names(&once)[0]), unfinished(folder)).unwrap();
    }
    assert_eq!(bed.keep_and_tell(&now, s, "20270104-080000", 3, true, &[&once]), Ok((false, 1, vec![0, 0])));
    assert!(names(&once).is_empty());
    let new = only(&now);
    bed.verify(&new, OTHER).unwrap();
    assert_eq!(bed.verify(&new, PASSWORD), Err(Code::UnlockFailed));
}

/// An attempt can wait for its disk until the keys were replaced and a new backup was made. For that attempt the
/// new one is of another vault.
#[test]
fn an_attempt_from_before_a_replacement_leaves_the_new_backup() {
    let bed = Bed::new();
    let s = bed.unlock();
    let folder = bed.aside();
    bed.keep(s, "20270101-080000").unwrap();
    let (file, hidden) = (only(&folder), folder.join("not yet there"));
    let name = file.file_stem().unwrap().to_str().unwrap();
    let hex = name.rsplit('-').next().unwrap();
    let place = PlaceId(std::array::from_fn(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).unwrap()));
    let before = VaultId([0; 16]);
    // Its session is over.
    assert_eq!(old_ones(&folder, place, before, &mut || false), Old::Some);
    // It was not over yet when asked, but then this file was not there yet either.
    std::fs::rename(&file, &hidden).unwrap();
    let mut asked = || std::fs::rename(&hidden, &file).is_ok();
    assert_eq!(old_ones(&folder, place, before, &mut asked), Old::Some);
    bed.verify(&file, PASSWORD).unwrap();
    assert_eq!(old_ones(&folder, place, before, &mut || true), Old::None);
    assert!(!file.exists());
}

/// Notes that cannot say that a replacement of the keys is over, as long as `stuck`.
struct Stuck(vault_platform::FileRegistry, Arc<std::sync::atomic::AtomicBool>);
struct StuckNote(Checkpoints, Arc<std::sync::atomic::AtomicBool>);

impl Registry for Stuck {
    fn current(&self) -> Result<Option<PlaceId>> {
        self.0.current()
    }
    fn set_current(&mut self, place: PlaceId) -> Result<()> {
        self.0.set_current(place)
    }
    fn checkpoint(&self, place: PlaceId) -> Checkpoints {
        Box::new(StuckNote(self.0.checkpoint(place), self.1.clone()))
    }
}
impl CheckpointStore for StuckNote {
    fn load(&self) -> Result<Option<vault_platform::Checkpoint>> {
        self.0.load()
    }
    fn save(&mut self, c: &vault_platform::Checkpoint) -> Result<()> {
        if c.next.is_none() && self.1.load(Ordering::Relaxed) { Err(VaultError::CheckpointUnavailable) } else { self.0.save(c) }
    }
}

/// Until then somebody could still put the old vault back, and only the old backups would be left of the new one.
#[test]
fn the_old_ones_stay_until_a_replacement_is_certain() {
    let mut bed = Bed::new();
    bed.close();
    let stuck = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let root = PathBuf::from(bed.folder());
    let b = bed.service.start(root.clone(), Box::new(Stuck(vault_platform::FileRegistry::new(root), stuck.clone()))).unwrap();
    let mut r = Request::new(&b).unwrap();
    r.tuple(2).unwrap();
    bed.handle = r.u64().unwrap();
    let s = bed.unlock();
    bed.change(s, 1);
    let folder = bed.aside();
    bed.keep(s, "20270101-080000").unwrap();
    let old = only(&folder);
    stuck.store(true, Ordering::Relaxed);
    bed.rotate(s);
    let s = bed.unlock_with(1, OTHER).unwrap();
    assert_eq!(bed.keep_and_tell(&folder, s, "20270102-080000", 3, true, &[]), Ok((true, 1, vec![1])));
    assert!(old.exists());
    stuck.store(false, Ordering::Relaxed);
    let s = bed.unlock_with(1, OTHER).unwrap();
    assert_eq!(bed.keep_and_tell(&folder, s, "20270102-090000", 3, true, &[]), Ok((false, 1, vec![0])));
    assert!(!old.exists());
}

/// Another place for the backups would not help, so it must not be taken for a full disk.
#[test]
fn damage_in_the_vault_is_not_blamed_on_the_disk_of_the_backup() {
    for size in [1000, limits::ITEM_ENVELOPE + 1] {
        let mut bed = Bed::new();
        let s = bed.unlock();
        bed.change(s, 1);
        bed.close();
        sql(&bed.place(), &format!("UPDATE objects SET envelope = zeroblob({size}) WHERE length(envelope) = (SELECT max(length(envelope)) FROM objects)"));
        assert_eq!(bed.open(), 1);
        let s = bed.unlock();
        assert_eq!(bed.keep(s, "20270101-080000"), Err(Code::IntegrityFailure));
        assert!(names(&bed.aside()).is_empty());
    }
}

#[test]
fn a_backup_that_cannot_be_made_leaves_nothing() {
    let bed = Bed::new();
    let s = bed.unlock();
    let folder = bed.aside();
    allow(&folder, 0o500);
    assert_eq!(bed.keep(s, "20270101-080000"), Err(Code::Storage));
    allow(&folder, 0o700);
    assert!(names(&folder).is_empty());
    assert_eq!(bed.keep_in(Path::new("relative"), s, "20270101-080000", 3, false, &[]), Err(Code::BadRequest));
    for time in ["", "2027-01-01", "20270101-08000", "../../../../x-y"] {
        assert_eq!(bed.keep(s, time), Err(Code::BadRequest), "{time}");
    }
    assert_eq!(bed.keep(s + 1, "20270101-080000"), Err(Code::SessionExpired));
    // As a crash leaves it.
    bed.keep(s, "20270101-080000").unwrap();
    let left = only(&folder).with_extension("gluonbackup.vlt-partial");
    std::fs::write(&left, "half").unwrap();
    bed.change(s, 1);
    // An attempt that fails takes nothing away, not even that.
    let taken = left.with_file_name(left.file_name().unwrap().to_str().unwrap().replace("-080000-", "-090000-"));
    std::fs::create_dir(&taken).unwrap();
    assert_eq!(bed.keep(s, "20270101-090000"), Err(Code::Storage));
    assert!(left.exists());
    std::fs::remove_dir(&taken).unwrap();
    bed.keep(s, "20270101-090000").unwrap();
    only(&folder);
}

/// Whenever the lock comes, it ends the backup or finds it finished. There is never half a file.
#[test]
fn a_lock_ends_it_at_any_moment() {
    let bed = Bed::new();
    let s = bed.unlock();
    for n in 1..60 {
        bed.change(s, n);
    }
    let start = Instant::now();
    bed.keep(s, "20270101-000000").unwrap();
    let whole = start.elapsed();
    let mut ended = 0;
    for i in 0..40u32 {
        let s = bed.unlock();
        bed.change(s, 100 + i as u8);
        let before = names(&bed.aside());
        let result = std::thread::scope(|t| {
            let keeping = t.spawn(|| bed.keep(s, &format!("20270101-0001{i:02}")));
            std::thread::sleep(whole * (i % 10) / 8);
            bed.call(Op::Lock, |w| _ = w.array(0)).unwrap();
            assert!(bed.call(Op::State, |w| _ = w.array(1).u64(s)).is_err());
            keeping.join().unwrap()
        });
        let now = names(&bed.aside());
        assert!(now.iter().all(|n| n.ends_with(".gluonbackup")), "{now:?}");
        match result {
            Ok(_) => _ = only(&bed.aside()),
            Err(e) => {
                assert_eq!(e, Code::SessionExpired);
                assert_eq!(now, before);
                ended += 1;
            }
        }
    }
    assert!(ended > 0);
}
