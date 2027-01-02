//! Sharing a whole vault with other people (docs/adr/0018-shared-vaults.md): one group for each, in which every
//! item of the vault is, also those that come into it later, and the name of the vault.
//!
//! An item has the same name in the group for everybody. For the device that made it, that name is made from its own;
//! everybody else keeps it under the name from the group. Which of the two it is can be seen from the name itself, so
//! no device has to remember it, or to know the group before the item comes from another device of the same owner.

use crate::share::{heads, inside, unread};
use crate::*;
use vault_format::ItemKind;
use vault_types::Digest;

/// The parts of a name in the group.
const MADE: usize = 8;
const MARK: usize = 3;
const CHECK: usize = 16 - MADE - MARK;
/// Writing them again for someone who came goes in steps that the next one can take up.
const AGAIN: usize = 50;
const DAY: u64 = 86400;

/// What `Shelf::place` says of the items in a vault that someone else shares. Nobody can give a vault of their own
/// such a name, so an item that says it is known as someone else's wherever it is.
fn foreign_place(group: &Digest) -> String {
    let id = named("gluon-share-vault", &[&group.0]);
    format!("@{}", id.0.iter().map(|b| format!("{b:02x}")).collect::<String>())
}
pub fn is_foreign(place: &str) -> bool {
    place.len() == 33 && place.strip_prefix('@').is_some_and(|p| p.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')))
}
pub(crate) fn arrives_in(group: &Digest) -> String {
    foreign_place(group)
}

/// The item that has the name of a vault: the same on every device, so that they meet.
pub fn vault_record(place: &str) -> ItemId {
    let mut id = ItemId([0; 16]);
    id.0.copy_from_slice(&vault_crypto::intent_digest(&[b"gluon-vault-name\0", place.as_bytes()].concat())[..16]);
    id
}
pub fn vault_name(place: &str, name: &str) -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::Vault, name);
    p.username = place.into();
    p
}

/// A name in the group: what it was made from, whose devices made it, and a check that it is one. Only the own devices
/// can tell that it is from one of them.
fn mark(group: &Digest, own: &Digest, id: &[u8]) -> [u8; MARK] {
    let mut mark = [0; MARK];
    mark.copy_from_slice(&named("gluon-share-vault-mark", &[&group.0, &own.0, &id[..MADE]]).0[..MARK]);
    mark
}
fn check(group: &Digest, id: &[u8]) -> [u8; CHECK] {
    let mut check = [0; CHECK];
    check.copy_from_slice(&named("gluon-share-vault-check", &[&group.0, &id[..MADE + MARK]]).0[..CHECK]);
    check
}
fn is_there(group: &Digest, id: ItemId) -> bool {
    id.0[MADE + MARK..] == check(group, &id.0)
}
fn is_ours(group: &Digest, own: &Digest, id: ItemId) -> bool {
    is_there(group, id) && id.0[MADE..MADE + MARK] == mark(group, own, &id.0)
}
/// What an item here is called in the group.
fn there(group: &Digest, own: &Digest, here: ItemId) -> ItemId {
    if is_there(group, here) {
        return here;
    }
    let mut id = named("gluon-share-vault-item", &[&group.0, &here.0]);
    let mark = mark(group, own, &id.0);
    id.0[MADE..MADE + MARK].copy_from_slice(&mark);
    let check = check(group, &id.0);
    id.0[MADE + MARK..].copy_from_slice(&check);
    id
}

/// The vault as its group sees it.
pub(crate) struct Inside {
    /// By their names there. Without what is in the trash: for everybody else that is gone.
    shown: BTreeMap<ItemId, ItemId>,
    trashed: BTreeMap<ItemId, ItemId>,
    /// What the group has of the name, and under which name.
    name: Option<(ItemId, String)>,
}

impl Inside {
    pub(crate) fn of<S: Storage, C: CheckpointStore>((place, group, own, apart): (&str, &Digest, &Digest, &BTreeSet<ItemId>), vault: &Vault<S, C>, s: &Session) -> Result<Self, VaultError> {
        let mut all = Self { shown: BTreeMap::new(), trashed: BTreeMap::new(), name: None };
        for item in vault.items(s)? {
            let p = match vault.read(s, item) {
                Ok((_, p)) => p,
                // It cannot say where it belongs. Left out, it would be deleted for everybody else.
                Err(VaultError::IntegrityFailure) => {
                    all.shown.insert(there(group, own, item), item);
                    continue;
                }
                Err(e) => return Err(e),
            };
            if p.kind == ItemKind::Vault && item == vault_record(place) {
                all.name = Some((inside(group), p.title.clone()));
            } else if !p.kind.is_hidden() && p.shelf.place == place && !apart.contains(&item) {
                let (shown, name) = (p.shelf.trashed.is_none(), there(group, own, item));
                let map = if shown { &mut all.shown } else { &mut all.trashed };
                // The one that came from here wins, if there is another one under the name of the group.
                if item != name || !map.contains_key(&name) {
                    map.insert(name, item);
                }
            }
        }
        Ok(all)
    }
    pub(crate) fn items(&self) -> Vec<ItemId> {
        self.shown.keys().copied().chain(self.name.iter().map(|n| n.0)).collect()
    }
    pub(crate) fn here(&self, there: ItemId) -> Option<ItemId> {
        self.shown.get(&there).copied()
    }
    /// The name alone, and not what this device calls the vault by.
    pub(crate) fn name(&self, there: ItemId) -> Option<ItemPayload> {
        self.name.as_ref().filter(|n| n.0 == there).map(|n| ItemPayload::new(ItemKind::Vault, &n.1))
    }
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

type Change = (ItemId, Option<RevisionId>, Option<ItemPayload>);

impl Link {
    /// As `step`, for all that is in this vault. `devices` is the group of the own ones.
    pub(crate) fn step_vault<S: Storage, C: CheckpointStore>(&mut self, devices: &Link, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Report> {
        let scope = self.scope.clone();
        let Scope::Vault { place, group, own, ours, apart } = &scope else {
            return Err(SyncError::NotAllowed);
        };
        let mine = |d: &Digest| devices.replica().knew(d);
        let Some(role) = self.replica().role()? else {
            return Ok(Report::default());
        };
        self.saving(vault, s, |client, vault| {
            let mut plan = client.look(&View::new(&scope, vault, s)?)?;
            let mut report = Report::default();
            let known = Inside::of((place, group, own, apart), vault, s).map_err(SyncError::Vault)?;
            let mut changes: Vec<Change> = vec![];
            for (item, content) in std::mem::take(&mut plan.bring) {
                // What another own device wrote comes from that one, with all that the owner keeps with it.
                let heads = client.replica().items()?.find(|(i, _)| **i == item).map_or(&[][..], |(_, v)| v);
                if heads.iter().any(|v| mine(&v.author)) {
                    continue;
                }
                // One of them made it, and it is on its way from there under its own name. Unless it was deleted.
                let known_here = known.shown.contains_key(&item) || known.trashed.contains_key(&item);
                if !known_here && is_ours(group, own, item) {
                    let made = devices.replica().items()?.find(|(i, _)| there(group, own, **i) == item);
                    if made.is_none_or(|(_, v)| v.iter().any(|v| v.content.is_some())) {
                        continue;
                    }
                }
                match arrived(vault, s, &known, (place, group, *ours), item, content.as_ref().map(|c| &c[..])) {
                    Ok(Some(c)) => changes.push(c),
                    Ok(None) => {}
                    Err(VaultError::IntegrityFailure | VaultError::UnsupportedFormat) => report.unusable.push(item),
                    Err(e) => return Err(SyncError::Vault(e)),
                }
            }
            for some in changes.chunks(AT_ONCE) {
                vault.bring(s, some).map_err(SyncError::Vault)?;
                report.brought += some.len();
            }
            if report.brought > 0 {
                plan = client.look(&View::new(&scope, vault, s)?)?;
            }
            let view = View::new(&scope, vault, s)?;
            let name = inside(group);
            report.conflicts = plan.conflicts.iter().filter_map(|i| view.here(*i)).collect();
            // Someone who has just come does not know what is there until all of it was written again. The name is the last.
            let settled = *ours || !heads_of(client, name)?.is_empty();
            plan.send.retain(|i| role >= Role::Write && settled && (*ours || *i != name));
            // Who wrote a version is shown to all, so nothing is written again only to save room.
            report.sending = client.full() && client.tidy(rng, &|_| false)? || client.send(rng, &view, &plan)?;
            if *ours && !report.sending && role >= Role::Write {
                let all: Vec<_> = client.replica().items()?.map(|(i, _)| *i).collect();
                let mut again = vec![];
                let mut size = 0;
                // The name at last, as above.
                for i in all.into_iter().filter(|i| *i != name).chain([name]) {
                    let more: usize = heads_of(client, i)?.iter().map(|v| v.content.as_ref().map_or(0, |c| c.len()) + 128).sum();
                    if unread(client, i)? {
                        if !again.is_empty() && (again.len() >= AGAIN || size + more > limits::CHANGES / 2 || i == name) {
                            break;
                        }
                        again.push(i);
                        size += more;
                    }
                }
                if !again.is_empty() {
                    client.reissue(rng, &again)?;
                    report.sending = true;
                }
            }
            report.sending = report.sending || client.tidy(rng, &|_| false)?;
            Ok(report)
        })
    }

    /// Which items here a reader has changed.
    pub(crate) fn differing<S: Storage, C: CheckpointStore>(&self, vault: &Vault<S, C>, s: &Session) -> Result<Vec<ItemId>> {
        let Scope::Vault { ours: false, group, .. } = &self.scope else {
            return Ok(vec![]);
        };
        if self.replica().role()? != Some(Role::Read) || heads(self, inside(group))?.is_empty() {
            return Ok(vec![]);
        }
        let view = View::new(&self.scope, vault, s)?;
        let heads: BTreeMap<ItemId, &[Version]> = self.replica().items()?.map(|(i, v)| (*i, v)).collect();
        let mut all = vec![];
        for (there, here) in view.inside.iter().flat_map(|i| &i.shown) {
            let mine = match view.read(*there) {
                Ok(c) => c,
                Err(VaultError::IntegrityFailure) => continue,
                Err(e) => return Err(SyncError::Vault(e)),
            };
            if !heads.get(there).is_some_and(|v| v.iter().any(|v| v.content.as_ref().is_some_and(|c| **c == *mine))) {
                all.push(*here);
            }
        }
        Ok(all)
    }

    /// What the group calls an item that is in this vault.
    pub(crate) fn called<S: Storage, C: CheckpointStore>(&self, vault: &Vault<S, C>, s: &Session, item: ItemId) -> Option<ItemId> {
        match &self.scope {
            Scope::Item { here, there, .. } => (*here == item).then_some(*there),
            Scope::Vault { place, group, own, .. } => vault.read(s, item).is_ok_and(|(_, p)| p.shelf.place == *place && !p.kind.is_hidden()).then(|| there(group, own, item)),
            _ => None,
        }
    }
}

fn heads_of(client: &Client, item: ItemId) -> Result<&[Version]> {
    Ok(client.replica().items()?.find(|(i, _)| **i == item).map_or(&[][..], |(_, v)| v))
}

/// What has to change here for something that someone else wrote, if anything.
fn arrived<S: Storage, C: CheckpointStore>(
    vault: &Vault<S, C>,
    s: &Session,
    known: &Inside,
    (place, group, ours): (&str, &Digest, bool),
    item: ItemId,
    content: Option<&[u8]>,
) -> Result<Option<Change>, VaultError> {
    if item == inside(group) {
        // Only its owner names it.
        if ours {
            return Ok(None);
        }
        let record = vault_record(place);
        let base = here(vault, s, record)?.0;
        let name = content.map(incoming).transpose()?;
        if name.as_ref().is_some_and(|p| p.kind != ItemKind::Vault || p.title.is_empty() || p.title.chars().count() > vault_types::limits::TAG_NAME) {
            return Err(VaultError::IntegrityFailure);
        }
        let new = name.map(|p| vault_name(place, &p.title));
        return Ok((base.is_some() || new.is_some()).then_some((record, base, new)));
    }
    let Some(content) = content else {
        let Some(item) = known.here(item) else { return Ok(None) };
        let (base, mut p) = vault.read(s, item)?;
        if !ours {
            return Ok(Some((item, Some(base), None)));
        }
        // Nobody else deletes an item of its owner. The same time on all of the owner's devices, as good as always.
        p.shelf.trashed = Some(now() / DAY * DAY);
        return Ok(Some((item, Some(base), Some(p))));
    };
    let mut p = incoming_shared(content)?;
    let item = match known.here(item).or_else(|| known.trashed.get(&item).copied()) {
        Some(item) => item,
        // Under any other name it could take the place of an item that has nothing to do with this vault.
        None if is_there(group, item) && here(vault, s, item)?.0.is_none() => item,
        None => return Err(VaultError::IntegrityFailure),
    };
    let (base, rules, mut shelf) = here(vault, s, item)?;
    (shelf.place, shelf.trashed) = (place.into(), None);
    (p.rules, p.shelf) = (rules, shelf);
    Ok(Some((item, base, Some(p))))
}
