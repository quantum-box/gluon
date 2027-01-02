//! The vaults that the items are sorted into (docs/adr/0017-vaults.md). On disk, and for the keys, there is only one.
//!
//! An item says in `Shelf::place` which one it is in. That never changes with the name, which is in an item of its
//! own. Vaults from before there were such items are called what the place says, and have none until they are renamed.

use super::*;
use std::collections::BTreeMap;
use vault_crypto::intent_digest;

/// In one step of the vault, as each writes the whole list of items again.
const AT_ONCE: usize = 500;

#[derive(Default)]
pub(crate) struct Place {
    /// Empty: the place says it, or it is the one that everybody has.
    given: String,
    /// The items that name it. More than one after a backup was brought back beside what other devices have.
    records: Vec<(ItemId, RevisionId)>,
    /// With those in the archive or the trash.
    used: usize,
    shown: usize,
}

impl Place {
    /// Empty if nobody knows it: for the one that everybody has, or when an item arrived without what names its vault.
    fn name<'a>(&'a self, place: &'a str) -> &'a str {
        if self.given.is_empty() && !is_made(place) { place } else { &self.given }
    }
}

/// As `name` makes them for new ones.
fn is_made(place: &str) -> bool {
    place.len() == 32 && place.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// All there are, and always the one that everybody has.
pub(crate) fn all(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<BTreeMap<String, Place>> {
    let mut all = BTreeMap::from([(String::new(), Place::default())]);
    each_of_all(vault, s, |id, revision, p| {
        if p.kind == ItemKind::Vault {
            let place = all.entry(p.username.clone()).or_default();
            // In the order of the items, so every device takes the same one.
            if place.records.is_empty() {
                place.given = p.title.clone();
            }
            place.records.push((id, revision));
        } else if !p.kind.is_hidden() {
            let place = all.entry(p.shelf.place.clone()).or_default();
            place.used += 1;
            place.shown += usize::from(!p.shelf.is_away());
        }
    })?;
    // What is only in the trash keeps no vault alive that nobody ever named.
    all.retain(|key, p| key.is_empty() || !p.records.is_empty() || p.shown > 0);
    Ok(all)
}

pub(crate) fn list(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Reply> {
    let all = all(vault, s)?;
    let mut sorted: Vec<_> = all.iter().map(|(key, p)| (!key.is_empty(), p.name(key).to_lowercase(), key, p)).collect();
    sorted.sort_by(|a, b| (a.0, &a.1, a.2).cmp(&(b.0, &b.1, b.2)));
    reply(sorted.len(), sorted.len() * 560, |w| {
        for (_, _, key, p) in &sorted {
            w.array(3).text(key).text(p.name(key)).u64(p.shown as u64);
        }
    })
}

/// The same item on every device that names the same vault, so that they meet.
fn record(place: &str) -> Outcome<ItemId> {
    let digest = intent_digest(&[b"gluon-vault-name\0", place.as_bytes()].concat());
    Ok(ItemId(digest.first_chunk().copied().ok_or(Code::BadRequest)?))
}

pub(crate) fn name(vault: &mut Vault<Store, Checkpoints>, s: &Session, which: Option<&str>, name: &str) -> Outcome<String> {
    let all = all(vault, s)?;
    let mut shelf = Shelf::default();
    shelf.place = name.into();
    if name.is_empty() || is_made(name) || !shelf.is_valid() {
        return Err(Code::BadRequest);
    }
    if all.iter().any(|(key, p)| Some(&**key) != which && p.name(key) == name) {
        return Err(Code::AlreadyExists);
    }
    let key = match which {
        Some(key) => key.to_owned(),
        None if all.len() > limits::VAULTS => return Err(Code::ResourceLimit),
        // Not the name, or a new one could be taken for one that was there before.
        None => random::<16>(&OsEntropy)?.iter().map(|b| format!("{b:02x}")).collect(),
    };
    let none = Place::default();
    let there = match which {
        Some(key) => all.get(key).ok_or(Code::NotFound)?,
        None => &none,
    };
    let mut p = ItemPayload::new(ItemKind::Vault, name);
    p.username = key.clone();
    let mut changes = vec![];
    match there.records.split_first() {
        Some(((id, revision), others)) => {
            changes.push((*id, Some(*revision), Some(p)));
            changes.extend(others.iter().map(|(id, revision)| (*id, Some(*revision), None)));
        }
        None => changes.push((record(&key)?, None, Some(p))),
    }
    vault.bring(s, &changes)?;
    Ok(key)
}

/// Nothing is lost by it: what is in the trash can still be taken out again.
pub(crate) fn drop(vault: &mut Vault<Store, Checkpoints>, s: &Session, which: &str, trash: bool) -> Outcome<usize> {
    if which.is_empty() {
        return Err(Code::BadRequest);
    }
    let there = all(vault, s)?.remove(which).ok_or(Code::NotFound)?;
    let (now, mut changes) = (unix_time(), vec![]);
    each_stored(vault, s, |id, revision, mut p| {
        if p.shelf.place == which {
            p.shelf.place.clear();
            if trash {
                p.shelf.trashed = p.shelf.trashed.or(Some(now));
            }
            changes.push((id, Some(revision), Some(p)));
        }
    })?;
    let moved = changes.len();
    // At last, so that one that was only begun can be ended by the same request.
    changes.extend(there.records.iter().map(|(id, revision)| (*id, Some(*revision), None)));
    for some in changes.chunks(AT_ONCE) {
        vault.bring(s, some)?;
    }
    Ok(moved)
}

/// An import knows vaults by their names. One that is called the same here takes the items in.
pub(crate) fn arriving(vault: &Vault<Store, Checkpoints>, s: &Session, items: &mut [ItemPayload]) -> Outcome<()> {
    let all = all(vault, s)?;
    for p in items.iter_mut().filter(|p| !p.shelf.place.is_empty()) {
        if let Some((key, _)) = all.iter().find(|(key, there)| there.name(key) == p.shelf.place) {
            p.shelf.place = key.clone();
        }
    }
    Ok(())
}
