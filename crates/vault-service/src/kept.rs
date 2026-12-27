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
    let mut all = vec![];
    for entry in std::fs::read_dir(folder).map_err(missing)? {
        let entry = entry.map_err(|_| Code::Storage)?;
        let Some(name) = entry.file_name().to_str().and_then(Name::read).filter(|n| n.place == place) else { continue };
        // What cannot be read is no backup of ours as far as anybody knows, and stays.
        let Ok(h) = backup_header(&entry.path()) else { continue };
        all.push(Ours { name, file: entry.path(), vault: h.identity.vault, head: h.head });
    }
    all.sort_by(|a, b| b.name.time.cmp(&a.name.time));
    Ok(all)
}

/// Goes on where a crash stopped an earlier attempt, which had a name of its own.
fn clear_unfinished(folder: &Path, place: PlaceId) {
    for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let name = entry.file_name();
        let left = name.to_str().and_then(|n| Name::read(n.strip_suffix(PARTIAL)?)).is_some_and(|n| n.place == place);
        if left && entry.file_type().is_ok_and(|t| t.is_file()) && std::fs::File::open(entry.path()).is_ok_and(|f| f.try_lock().is_ok()) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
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
            clear_unfinished(&folder, place);
            (1, write_aside(&file, reach)?, file)
        }
    };

    // From here on there is a good one, whatever becomes of the rest. What cannot be deleted now is found
    // again the next time.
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
    if old_may_go && settled {
        for o in there.iter().filter(|o| o.vault != vault) {
            let _ = std::fs::remove_file(&o.file);
        }
        for o in before.iter().filter(|f| **f != folder).filter_map(|f| ours(f, place).ok()).flatten().filter(|o| o.vault != vault) {
            let _ = std::fs::remove_file(&o.file);
        }
    }
    reply(2, 16, |w| _ = w.u64(made).u64(items as u64))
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
