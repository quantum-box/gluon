//! Letting go of old changes, so that the server does not fill up (docs/adr/0008-sync.md).
//!
//! A change is of no use any more when every version in it was replaced. The server cannot tell, as all of that
//! is sealed, and is not believed. So a device that manages the others, and has read everything, says it: in a
//! signed and sealed *note* it names every version that still counts. The note is an ordinary change to an item
//! that no vault has. In one step the server puts it in its place and drops the commits that it does not name.
//! The lists of devices and the keys all stay.
//!
//! Who has everything from before the note goes on as if nothing had happened. Who comes later, or was away,
//! gets what stayed, and `rebuild` makes of it exactly what the others have.

use crate::replica::Chain;
use crate::wire::*;
use crate::*;
use std::collections::{BTreeMap, BTreeSet};
use vault_format::cbor::Reader;

/// Also how the notes about sharing begin, and no item does. A program from before this passes over it.
const NOTE: u8 = 0x86;

/// The name of the note among the items of a group. Nothing outside this crate ever sees it.
pub(crate) fn place(group: &Digest) -> ItemId {
    named("gluon-sync-kept", &[&group.0])
}

/// A commit of which something still counts.
#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) struct Live {
    device: Digest,
    count: u64,
    /// Which of its changes.
    pub(crate) indices: BTreeSet<u64>,
}

/// What the note says. Of how far each device had come, the header of its commit tells.
#[derive(Clone, PartialEq, Eq, Debug)]
pub(crate) struct Kept {
    pub(crate) commits: BTreeMap<Digest, Live>,
    /// The number of the list that each device last wrote under.
    pub(crate) lists: BTreeMap<Digest, u64>,
}

impl Kept {
    pub(crate) fn encode(&self) -> Zeroizing<Vec<u8>> {
        let mut w = Writer::default();
        w.array(6).u64(FORMAT).text("gluon-sync-kept").u64(SUITE).array(self.lists.len());
        for (device, list) in &self.lists {
            w.array(2).bytes(&device.0).u64(*list);
        }
        w.array(self.commits.len());
        for (commit, l) in &self.commits {
            w.array(4).bytes(&commit.0).bytes(&l.device.0).u64(l.count).array(l.indices.len());
            for i in &l.indices {
                w.u64(*i);
            }
        }
        w.u64(0);
        let out = w.finish();
        debug_assert_eq!(out[0], NOTE);
        out
    }

    fn decode(bytes: &[u8]) -> Result<Self, VaultError> {
        let bad = VaultError::IntegrityFailure;
        let exactly = |r: &mut Reader<'_>, n| if r.array(n)? == n { Ok(()) } else { Err(bad) };
        let mut r = Reader::new(bytes, limits::CHANGES)?;
        exactly(&mut r, 6)?;
        if r.u64()? != FORMAT || r.text(32)? != "gluon-sync-kept" || r.u64()? != SUITE {
            return Err(VaultError::UnsupportedFormat);
        }
        let mut lists = BTreeMap::new();
        for _ in 0..r.array(usize::MAX)? {
            exactly(&mut r, 2)?;
            let (device, list) = (Digest(r.fixed()?), r.u64()?);
            if lists.last_key_value().is_some_and(|(last, _)| *last >= device) {
                return Err(bad);
            }
            lists.insert(device, list);
        }
        let mut commits: BTreeMap<Digest, Live> = BTreeMap::new();
        for _ in 0..r.array(usize::MAX)? {
            exactly(&mut r, 4)?;
            let (commit, device, count) = (Digest(r.fixed()?), Digest(r.fixed()?), r.u64()?);
            let mut indices = BTreeSet::new();
            for _ in 0..r.array(limits::CHANGE_COUNT)? {
                let i = r.u64()?;
                if indices.last().is_some_and(|last| *last >= i) {
                    return Err(bad);
                }
                indices.insert(i);
            }
            if count == 0 || indices.is_empty() || commits.last_key_value().is_some_and(|(last, _)| *last >= commit) {
                return Err(bad);
            }
            commits.insert(commit, Live { device, count, indices });
        }
        if r.u64()? != 0 {
            return Err(VaultError::UnsupportedFormat);
        }
        r.end()?;
        Ok(Self { commits, lists })
    }
}

impl Replica {
    /// Every version that counts, but for those in `without`.
    pub(crate) fn live(&self, without: impl Fn(&VersionId) -> bool) -> Result<Kept> {
        let mut commits = BTreeMap::<Digest, Live>::new();
        for v in self.heads.values().flatten().filter(|v| !without(&v.id)) {
            let (device, count) = *self.commits.get(&v.id.commit).ok_or(SyncError::Missing)?;
            commits.entry(v.id.commit).or_insert(Live { device, count, indices: BTreeSet::new() }).indices.insert(v.id.index);
        }
        Ok(Kept { commits, lists: self.chains.iter().map(|(d, c)| (*d, c.state)).collect() })
    }

    /// Whether this device may say what counts: it manages the others, and could read everything from the first.
    pub(crate) fn may_tidy(&self) -> bool {
        self.joined() && !self.conflicting && self.role() == Ok(Some(Role::Manage)) && self.read_all()
    }

    /// Items that stand alone and may be written again under the newest key: nobody gets to read anything
    /// that they could not read before. With what the version is and how long.
    pub(crate) fn movable(&self) -> BTreeMap<VersionId, (ItemId, &Version)> {
        let newest = self.newcomer();
        let alone = self.items().into_iter().flatten().filter_map(|(i, v)| if let [v] = v { Some((*i, v)) } else { None });
        alone.filter(|(_, v)| v.list >= newest).map(|(i, v)| (v.id, (i, v))).collect()
    }

    /// The first list of the member who came last.
    fn newcomer(&self) -> u64 {
        self.members().into_iter().flatten().map(|(_, m)| m.since).max().unwrap_or(0)
    }

    /// Someone came since the last note, and cannot read it.
    pub(crate) fn note_unread(&self) -> bool {
        self.kept.is_some() && self.heads.get(&place(&self.group)).into_iter().flatten().any(|v| v.list < self.newcomer())
    }

    /// Each version that counts, also those of the note, with the length of what is in it.
    pub(crate) fn lengths(&self) -> impl Iterator<Item = (VersionId, usize)> {
        self.heads.values().flatten().map(|v| (v.id, v.content.as_ref().map_or(0, |c| c.len()) + 64))
    }

    /// How long a note would be now.
    pub(crate) fn note_length(&self) -> Result<usize> {
        Ok(self.live(|_| false)?.encode().len())
    }

    /// The note, and with it these versions once more, so that the commits they were in can go too.
    pub(crate) fn tidy(&self, rng: &dyn Entropy, again: &[VersionId]) -> Result<Vec<u8>> {
        if !self.may_tidy() {
            return Err(SyncError::NotAllowed);
        }
        let movable = self.movable();
        let mut edits = Vec::with_capacity(again.len() + 1);
        for id in again {
            let (item, v) = movable.get(id).ok_or(SyncError::Refused)?;
            edits.push(Edit { item: *item, replaces: vec![*id], content: v.content.as_ref().map(|c| &c[..]) });
        }
        let item = place(&self.group);
        let before: Vec<_> = self.heads.get(&item).into_iter().flatten().map(|v| v.id).take(limits::REPLACES).collect();
        let gone: BTreeSet<_> = again.iter().chain(&before).copied().collect();
        let kept = self.live(|v| gone.contains(v))?.encode();
        edits.push(Edit { item, replaces: before, content: Some(&kept) });
        self.commit(rng, &edits)
    }

    /// The note in a commit, if it is from a device that may write one.
    pub(crate) fn note_in(&self, number: u64, author: &Digest, changes: &[Change]) -> Option<Kept> {
        let content = changes.iter().find(|c| c.item == place(&self.group))?.content.as_ref()?;
        (self.state(number).role(author) == Some(Role::Manage)).then(|| Kept::decode(content).ok())?
    }

    /// Remembers the note only if it says what this device sees itself. Otherwise nothing is thrown away here:
    /// a newer device, or one whose owner has passed over a conflict, may see it differently.
    pub(crate) fn noted(&mut self, commit: Digest, note: Option<Kept>) {
        let Some(mut note) = note else { return };
        // The commit itself came after what it describes.
        let Ok(mut mine) = self.live(|v| v.commit == commit) else {
            return;
        };
        let author = self.commits[&commit].0;
        (_, _) = (note.lists.remove(&author), mine.lists.remove(&author));
        if note == mine {
            self.kept = Some(commit);
        }
    }

    /// Which commits the server has to keep when it takes this message, if it is a note.
    pub(crate) fn keeps(&self, message: &[u8]) -> Result<Option<BTreeSet<Digest>>> {
        let e = Envelope::read(message)?;
        if e.kind != Kind::Commit {
            return Ok(None);
        }
        let (h, sealed) = Header::decode(e.body).map_err(refused)?;
        let number = self.number(&h.state)?;
        let key = self.epochs.get(&number).ok_or(SyncError::Missing)?;
        let changes = h.open(&commit_key(key, &self.group, number), &sealed).map_err(refused)?;
        Ok(self.note_in(number, &h.device, &changes).map(|k| k.commits.into_keys().collect()))
    }

    /// The commits that still count, and the last note. Everything else before that is of no use.
    pub(crate) fn needed(&self) -> BTreeSet<Digest> {
        self.heads.values().flatten().map(|v| v.id.commit).chain(self.kept).collect()
    }

    /// Makes from what the server kept what a device has that saw everything. `messages` are all up to the note,
    /// which is the last one. `anchor` is a list that is known to be right, and may come only after the note. Of
    /// `later`, what came after it, only the keys for this device are taken.
    ///
    /// The server has no say in what is missing: the note is signed by a device that manages the others under the
    /// newest list, and everything that it names must be here, with the signature of the one who wrote it.
    pub(crate) fn rebuild<'a>(device: Device, group: Digest, anchor: Digest, messages: impl Iterator<Item = &'a [u8]>, later: impl Iterator<Item = &'a [u8]>) -> Result<Self> {
        let mut r = Self::empty(device, group, anchor);
        let mut all = Vec::new();
        for m in messages {
            match Envelope::read(m) {
                Ok(e) => all.push(e),
                Err(SyncError::Refused) => {} // passed over by everyone
                Err(e) => return Err(e),
            }
        }
        let note = all.pop().filter(|e| e.kind == Kind::Commit).ok_or(SyncError::Refused)?;

        // What a list says about commits is looked at below, when it is known how far each device had come.
        r.rebuilding = true;
        for (kind, e) in [Kind::State, Kind::Package].iter().flat_map(|k| all.iter().map(move |e| (k, e))).filter(|(k, e)| e.kind == **k) {
            let done = if *kind == Kind::State { r.receive_state(e) } else { r.receive_package(e) };
            match done {
                // Of two lists after the same one, the author of the note went on from the one that follows here.
                Ok(_) | Err(SyncError::Refused | SyncError::Conflicting) => {}
                // Keys for a list that nobody took. If others are missing, the note does not open.
                Err(SyncError::Missing) if *kind == Kind::Package => {}
                Err(e) => return Err(e),
            }
        }
        r.rebuilding = false;
        for e in later.filter_map(|m| Envelope::read(m).ok()).filter(|e| e.kind == Kind::Package) {
            let Ok(p) = Package::decode(e.body) else {
                continue;
            };
            if p.group != group || p.to != r.me {
                continue;
            }
            // The lists that are here say which keys are right, whatever list this came with.
            let keys = p.open(&r.device.open).map_err(refused)?;
            let right = |n: &u64, k: &_| r.states.get((*n as usize).wrapping_sub(1)).is_some_and(|(_, s)| epoch_check(k, &group, *n) == s.check);
            let keys: Vec<_> = keys.into_iter().filter(|(n, k)| right(n, k)).collect();
            r.epochs.extend(keys);
        }

        let (h, sealed) = Header::decode(note.body).map_err(refused)?;
        let (newest, list) = r.states.last().ok_or(SyncError::Missing)?;
        let (number, author) = (list.number, list.members.get(&h.device).filter(|m| m.role == Role::Manage).ok_or(SyncError::Refused)?);
        if h.group != group || h.state != *newest {
            return Err(SyncError::Refused);
        }
        note.verify(&author.keys.sign)?;
        let key = r.epochs.get(&number).ok_or(SyncError::Missing)?;
        let changes = h.open(&commit_key(key, &group, number), &sealed).map_err(refused)?;
        let Kept { commits, lists } = r.note_in(number, &h.device, &changes).ok_or(SyncError::Refused)?;

        let own = h.previous.map(|last| Mark { device: h.device, count: h.count - 1, last });
        if h.seen.iter().any(|m| m.device == h.device) {
            return Err(SyncError::Refused);
        }
        for m in h.seen.iter().copied().chain(own) {
            let state = *lists.get(&m.device).filter(|s| (1..=number).contains(s)).ok_or(SyncError::Refused)?;
            r.chains.insert(m.device, Chain { count: m.count, last: Some(m.last), known: [(m.count, m.last)].into(), state });
            r.commits.insert(m.last, (m.device, m.count));
        }
        if lists.len() != r.chains.len() {
            return Err(SyncError::Refused);
        }

        let here: BTreeMap<Digest, &Envelope<'_>> = all.iter().filter(|e| e.kind == Kind::Commit).map(|e| (e.digest, e)).collect();
        for (digest, live) in &commits {
            let e = here.get(digest).ok_or(SyncError::Missing)?;
            r.take_live(e, live)?;
        }
        // Only now, when every commit that is here is in its chain.
        for (_, s) in &r.states {
            r.include(&s.seen)?;
        }

        let chain = r.chains.entry(h.device).or_default();
        if chain.state > number {
            return Err(SyncError::Refused);
        }
        chain.push(note.digest, number);
        r.commits.insert(note.digest, (h.device, h.count));
        r.apply(note.digest, h.device, number, changes);
        r.heads.retain(|_, v| !v.is_empty());
        (r.gaps, r.kept) = (true, Some(note.digest));
        Ok(r)
    }

    /// One commit that the note names, with the same rules as for a new one.
    fn take_live(&mut self, e: &Envelope<'_>, live: &Live) -> Result<()> {
        let (h, sealed) = Header::decode(e.body).map_err(refused)?;
        if h.group != self.group || (h.device, h.count) != (live.device, live.count) {
            return Err(SyncError::Refused);
        }
        let number = self.number(&h.state)?;
        let author = self.state(number).members.get(&h.device).filter(|m| m.role >= Role::Write).ok_or(SyncError::Refused)?;
        e.verify(&author.keys.sign)?;
        // Of a device that could not write any more, or not for a while, only what that list counted.
        for (_, s) in &self.states[number as usize - 1..] {
            let counted = s.seen.iter().find(|m| m.device == h.device).map_or(0, |m| m.count);
            if s.role(&h.device) < Some(Role::Write) && counted < h.count {
                return Err(SyncError::Refused);
            }
        }
        let chain = self.chains.get_mut(&h.device).filter(|c| h.count <= c.count && number <= c.state).ok_or(SyncError::Refused)?;
        let fits = |count, digest: &Digest| chain.known.get(&count).is_none_or(|d| d == digest);
        if !fits(h.count, &e.digest) || h.previous.is_some_and(|p| !fits(h.count - 1, &p)) {
            return Err(SyncError::Refused);
        }
        chain.known.insert(h.count, e.digest);
        if let Some(p) = h.previous {
            chain.known.insert(h.count - 1, p);
        }
        self.commits.insert(e.digest, (h.device, h.count));
        self.include(&h.seen)?;

        let changes = match self.epochs.get(&number) {
            Some(k) => h.open(&commit_key(k, &self.group, number), &sealed).map_err(refused)?,
            None if self.state(number).role(&self.me).is_some() => return Err(SyncError::Missing),
            // From before this device came. It has no part in it.
            None => return Ok(()),
        };
        if live.indices.last().is_some_and(|i| *i >= changes.len() as u64) {
            return Err(SyncError::Refused);
        }
        let live = changes.into_iter().enumerate().filter(|(i, _)| live.indices.contains(&(*i as u64)));
        for (index, c) in live {
            let id = VersionId { commit: e.digest, index: index as u64 };
            let heads = self.heads.entry(c.item).or_default();
            heads.push(Version { id, author: h.device, list: number, content: c.content });
            heads.sort_by_key(|v| v.id);
        }
        Ok(())
    }

    /// Whether this can take the place of `old`, which this device had before it was away: nothing that it knew is
    /// denied. `Missing` if this is less, `Conflicting` if it is something else.
    pub(crate) fn succeeds(&mut self, old: &Self) -> Result<()> {
        if self.group != old.group || self.me != old.me {
            return Err(SyncError::Refused);
        }
        for (i, (digest, _)) in old.states.iter().enumerate() {
            match self.states.get(i) {
                None => return Err(SyncError::Missing),
                Some((d, _)) if d != digest => return Err(SyncError::Conflicting),
                _ => {}
            }
        }
        for (device, was) in &old.chains {
            let now = self.chains.get(device).filter(|c| c.count >= was.count).ok_or(SyncError::Missing)?;
            if was.known.iter().any(|(count, d)| now.known.get(count).is_some_and(|n| n != d)) {
                return Err(SyncError::Conflicting);
            }
        }
        // The devices stay as they are until the owner has looked.
        if old.conflicting && self.states.len() > old.states.len() {
            return Err(SyncError::Conflicting);
        }
        self.conflicting = old.conflicting;
        Ok(())
    }

    /// Whether both would show the same and accept the same.
    pub(crate) fn equals(&self, other: &Self) -> bool {
        let heads = |r: &Self| {
            r.heads.iter().filter(|(_, v)| !v.is_empty()).map(|(i, v)| (*i, v.iter().map(|v| (v.id, v.author, v.list, v.content.clone())).collect())).collect::<Vec<(_, Vec<_>)>>()
        };
        let lists = |r: &Self| r.states.iter().map(|(d, _)| *d).collect::<Vec<_>>();
        let chains = |r: &Self| r.chains.iter().map(|(d, c)| (*d, c.count, c.last, c.state)).collect::<Vec<_>>();
        (lists(self), chains(self), self.epochs.keys().collect::<Vec<_>>(), self.joined()) == (lists(other), chains(other), other.epochs.keys().collect::<Vec<_>>(), other.joined())
            && heads(self) == heads(other)
    }
}
