//! Backups that are made without the owner, and which of them go again.

use super::*;
use std::collections::HashSet;
use vault_protocol::{Reach, backup_header, verify_aside, write_aside};
use vault_store::PARTIAL;

/// How many folders of before are looked at.
const FOLDERS_MAX: usize = 16;

/// One of our own names. Whatever is called anything else is never touched, also a file that was renamed.
struct Name {
    place: PlaceId,
    /// `20270131-235959`, which sorts by time.
    time: String,
}

fn is_time(t: &str) -> bool {
    t.len() == 15 && t.bytes().enumerate().all(|(i, b)| if i == 8 { b == b'-' } else { b.is_ascii_digit() })
}

impl Name {
    fn text(&self) -> String {
        format!("Gluon-auto-{}-{}.gluonbackup", self.time, self.place)
    }
    fn read(name: &str) -> Option<Self> {
        let rest = name.strip_prefix("Gluon-auto-")?.strip_suffix(".gluonbackup")?;
        let (time, place) = (rest.get(..15)?, rest.get(15..)?.strip_prefix('-')?);
        Some(Self { place: PlaceId::from_name(place).filter(|_| is_time(time))?, time: time.into() })
    }
    fn day(&self) -> &str {
        &self.time[..8]
    }
}

struct Ours {
    name: Name,
    file: PathBuf,
    vault: VaultId,
    head: Digest,
}

/// The files here that this place made, the latest first. A place keeps its number when the keys are
/// replaced, and the vault in it gets another one.
fn ours(folder: &Path, place: PlaceId) -> Outcome<Vec<Ours>> {
    Ok(look(folder, place)?.0)
}

/// Also whether one of them could not be read just now, so that nobody knows what it is.
fn look(folder: &Path, place: PlaceId) -> Outcome<(Vec<Ours>, bool)> {
    let (mut all, mut unread) = (vec![], false);
    for entry in std::fs::read_dir(folder).map_err(missing)? {
        let entry = entry.map_err(|_| Code::Storage)?;
        let Some(name) = entry.file_name().to_str().and_then(Name::read).filter(|n| n.place == place) else { continue };
        // What cannot be read is no backup of ours as far as anybody knows, and stays.
        match backup_header(&entry.path()) {
            Ok(h) => all.push(Ours { name, file: entry.path(), vault: h.identity.vault, head: h.head }),
            Err(e) => unread |= e == VaultError::Storage,
        }
    }
    all.sort_by(|a, b| b.name.time.cmp(&a.name.time));
    Ok((all, unread))
}

/// Whether a folder holds backups from before a replacement of the keys.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) enum Old {
    None = 0,
    Some = 1,
    Unknown = 2,
}

/// Deletes those from before a replacement of the keys, if they `may_go`, and looks what is there after that.
/// `may_go` is asked after the folder was read. If the keys of `vault` are in use then, none of the files
/// found can be from after another replacement, however long the disk took. Later answers count for nothing.
pub(crate) fn old_ones(folder: &Path, place: PlaceId, vault: VaultId, may_go: &mut dyn FnMut() -> bool) -> Old {
    let old: Vec<_> = ours(folder, place).into_iter().flatten().filter(|o| o.vault != vault).collect();
    let may_go = may_go();
    // An unfinished one may be whole, and only lack its name.
    let unfinished = may_go && !clear_unfinished(folder, place);
    if may_go {
        for o in old {
            let _ = std::fs::remove_file(&o.file);
        }
    }
    match look(folder, place) {
        Ok((all, _)) if all.iter().any(|o| o.vault != vault) => Old::Some,
        Ok((_, false)) if !unfinished => Old::None,
        _ => Old::Unknown,
    }
}

/// Goes on where a crash stopped an earlier attempt, which had a name of its own. Whether none is left.
fn clear_unfinished(folder: &Path, place: PlaceId) -> bool {
    let mut clear = true;
    for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let name = entry.file_name();
        let left = name.to_str().and_then(|n| Name::read(n.strip_suffix(PARTIAL)?)).is_some_and(|n| n.place == place);
        if left && entry.file_type().is_ok_and(|t| t.is_file()) {
            let abandoned = std::fs::File::open(entry.path()).is_ok_and(|f| f.try_lock().is_ok());
            clear &= abandoned && std::fs::remove_file(entry.path()).is_ok();
        }
    }
    clear
}

fn missing(e: std::io::Error) -> Code {
    if e.kind() == std::io::ErrorKind::NotFound { Code::NotFound } else { Code::Storage }
}

pub(crate) fn keep(slot: &Mutex<Slot>, mut r: Request<'_>) -> Outcome<Reply> {
    r.tuple(6)?;
    let (claimed, folder, time) = (r.u64()?, path(&mut r)?, r.text(limits::SHORT_FIELD)?.to_owned());
    let days = usize::try_from(r.u64()?).ok().filter(|d| *d > 0 && is_time(&time)).ok_or(Code::BadRequest)?;
    let old_may_go = r.flag()?;
    let before = (0..r.array(FOLDERS_MAX)?).map(|_| path(&mut r)).collect::<Outcome<Vec<_>>>()?;
    r.end()?;

    let (place, vault, head, settled) = {
        let slot = guard(slot);
        let (session, v) = (slot.current(claimed)?, slot.vault.as_ref().ok_or(Code::NotFound)?);
        let place = slot.registry.current()?.ok_or(Code::NotFound)?;
        // Until a replacement of the keys is certain, somebody may still put the old vault back.
        let settled = matches!(v.status(session)?, Status::Normal | Status::Replaced);
        (place, v.identity(session)?.vault, v.head(session)?, settled)
    };
    // One step at a time under the lock. Everything that waits for a disk is outside.
    let reach: &mut Reach<'_, Store, Checkpoints> = &mut |step| {
        let slot = guard(slot);
        let session = slot.current(claimed).map_err(|_| VaultError::SessionExpired)?;
        step(slot.vault.as_ref().ok_or(VaultError::SessionExpired)?, session)
    };

    let there = ours(&folder, place)?;
    let latest = there.iter().find(|o| o.vault == vault && o.head == head);
    let still_good = match latest.map(|o| (verify_aside(&o.file, reach), &o.file)) {
        Some((Ok(items), file)) => Some((items, file.clone())),
        Some((Err(e @ (VaultError::SessionExpired | VaultError::RevisionConflict)), _)) => return Err(e.into()),
        _ => None,
    };
    let (made, items, good) = match still_good {
        Some((items, file)) => (0, items, file),
        None => {
            let file = folder.join(Name { place, time }.text());
            let items = write_aside(&file, reach)?;
            // An unfinished one may be whole, so it stays as long as nothing better is there.
            clear_unfinished(&folder, place);
            (1, items, file)
        }
    };

    // From here on there is a good one, whatever becomes of the rest. What cannot be deleted now is told, and
    // found again the next time.
    let newest = Name::read(good.file_name().and_then(|n| n.to_str()).unwrap_or_default()).ok_or(Code::Storage)?;
    let mut kept = HashSet::from([newest.day().to_owned()]);
    for o in there.iter().filter(|o| o.vault == vault && o.file != good) {
        // With the same head it is a damaged one, or a second one of the same.
        if o.head == head || kept.contains(o.name.day()) || kept.len() >= days {
            let _ = std::fs::remove_file(&o.file);
        } else {
            kept.insert(o.name.day().to_owned());
        }
    }
    let may_go = old_may_go && settled;
    // This may have waited so long for a disk that the vault was locked, and its keys replaced, meanwhile.
    let mut still = || may_go && reach(&mut |_, _| Ok(())).is_ok();
    let here = old_ones(&folder, place, vault, &mut still);
    let mut old = vec![here];
    for f in &before {
        // Not looked at as long as nothing there may go: it may be a disk that does not answer.
        old.push(if *f == folder { here } else if may_go { old_ones(f, place, vault, &mut still) } else { Old::Unknown });
    }
    reply(3, 16 + old.len(), |w| {
        w.u64(made).u64(items as u64).array(old.len());
        for o in &old {
            w.u64(*o as u64);
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_our_own_names_are_read() {
        let name = Name { place: PlaceId([0xab; 16]), time: "20270131-235959".into() }.text();
        assert_eq!(Name::read(&name).unwrap().text(), name);
        assert_eq!(Name::read(&name).unwrap().day(), "20270131");
        for other in ["Gluon-2027-01-31-235959.gluonbackup", "", &name[1..], &name.replace("235959", "23595x"), &format!("{name} 2"), &name.replace("abab", "あab")] {
            assert!(Name::read(other).is_none(), "{other}");
        }
    }
}
