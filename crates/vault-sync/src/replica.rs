//! What one device has accepted, and the rules for accepting more.

use crate::wire::*;
use crate::*;
use std::collections::{BTreeMap, BTreeSet};
use vault_crypto::{EpochKey, Key, random};
use vault_format::{Sealed, cbor::Reader};
use vault_types::ItemId;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Received {
    New,
    /// Seen before, or meant for another device.
    Nothing,
}

/// Which earlier contents a new device can open. The keys of the others are never sent to it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum History {
    /// For another device of the same owner.
    All,
    /// For another person. They see an item only once it was written again, with `reissue` or by an edit.
    FromNow,
}

/// One version of an item that nothing has replaced. Two of them are a conflict, which only a person settles.
#[derive(Clone)]
pub struct Version {
    pub id: VersionId,
    /// The device that wrote it.
    pub author: Digest,
    /// The number of the list that it was written under. Whoever came with a later one, and was not given the
    /// earlier keys, cannot read it.
    pub list: u64,
    /// `None`: deleted.
    pub content: Option<Zeroizing<Vec<u8>>>,
}

pub struct Edit<'a> {
    pub item: ItemId,
    /// The versions that the owner had in front of them. All others stay.
    pub replaces: Vec<VersionId>,
    /// `None` deletes.
    pub content: Option<&'a [u8]>,
}

/// How far this device had come. Kept where the server and the stored messages cannot reach, so that a stored
/// history that was cut short is noticed.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Checkpoint {
    group: Digest,
    state: Digest,
    marks: Vec<Mark>,
}

impl Checkpoint {
    pub(crate) fn group(&self) -> Digest {
        self.group
    }
    pub(crate) fn state(&self) -> Digest {
        self.state
    }
    pub fn encode(&self) -> Vec<u8> {
        let mut w = Writer::default();
        w.map(4).f(0).u64(FORMAT).f(1).bytes(&self.group.0).f(2).bytes(&self.state.0);
        write_marks(w.f(3), &self.marks);
        w.finish_public()
    }
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let read = || {
            let mut r = Reader::new(bytes, limits::MESSAGE)?;
            let fields = r.map_len(usize::MAX)?;
            if r.f(0)?.u64()? != FORMAT {
                return Err(VaultError::UnsupportedFormat);
            }
            let c = Self { group: Digest(r.f(1)?.fixed()?), state: Digest(r.f(2)?.fixed()?), marks: read_marks(r.f(3)?)? };
            r.end()?;
            if fields == 4 { Ok(c) } else { Err(VaultError::IntegrityFailure) }
        };
        read().map_err(refused)
    }
}

/// Everything accepted from one device.
#[derive(Default)]
pub(crate) struct Chain {
    pub count: u64,
    pub last: Option<Digest>,
    /// By their number. Some are not here if this was made from what was left after tidying.
    pub known: BTreeMap<u64, Digest>,
    /// The number of the list it last wrote under.
    pub state: u64,
}

impl Chain {
    pub fn push(&mut self, commit: Digest, state: u64) {
        self.count += 1;
        (self.last, self.state) = (Some(commit), state);
        self.known.insert(self.count, commit);
    }
}

/// A commit from before this device could open anything.
struct Closed {
    digest: Digest,
    header: Header,
    sealed: Sealed,
    state: u64,
}

pub struct Replica {
    pub(crate) device: Device,
    pub(crate) me: Digest,
    pub(crate) group: Digest,
    /// The list that this device was told to trust. Until it has arrived, nothing counts.
    anchor: Option<Digest>,
    /// The list with number n is at n - 1.
    pub(crate) states: Vec<(Digest, State)>,
    /// Every device that was ever in a list. None comes back under the same keys.
    known: BTreeSet<Digest>,
    pub(crate) epochs: BTreeMap<u64, Key<EpochKey>>,
    pub(crate) chains: BTreeMap<Digest, Chain>,
    /// With who wrote it, and its number there.
    pub(crate) commits: BTreeMap<Digest, (Digest, u64)>,
    pub(crate) heads: BTreeMap<ItemId, Vec<Version>>,
    closed: Vec<Closed>,
    pub(crate) conflicting: bool,
    /// Made from what was left after tidying: not every earlier commit is known.
    pub(crate) gaps: bool,
    /// The commit with the last note about what still counts, if this device sees it the same way.
    pub(crate) kept: Option<Digest>,
    /// What the lists say about commits cannot be compared yet.
    pub(crate) rebuilding: bool,
}

impl Replica {
    /// Starts a group with this device alone. Returns what to store and to send.
    pub fn found(rng: &dyn Entropy, device: Device) -> Result<(Self, Vec<Vec<u8>>)> {
        let group = Digest(random(rng).map_err(SyncError::Vault)?);
        let me = device.keys.id();
        let members = BTreeMap::from([(me, Member { keys: device.keys.clone(), role: Role::Manage, since: 1 })]);
        let key = Key::generate(rng).map_err(SyncError::Vault)?;
        let first = State { group, number: 1, previous: None, author: me, check: epoch_check(&key, &group, 1), seen: vec![], members };
        let message = envelope(Kind::State, &first.encode(), Some(&device.sign))?;
        let anchor = Envelope::read(&message)?.digest;
        let package = Package::seal(rng, (group, anchor), &device.keys, [(1, &key)].into_iter())?;
        let mut replica = Self::empty(device, group, anchor);
        replica.receive(&message)?;
        replica.receive(&package)?;
        Ok((replica, vec![message, package]))
    }

    pub(crate) fn empty(device: Device, group: Digest, anchor: Digest) -> Self {
        Self {
            me: device.keys.id(),
            device,
            group,
            anchor: Some(anchor),
            states: vec![],
            known: BTreeSet::new(),
            epochs: BTreeMap::new(),
            chains: BTreeMap::new(),
            commits: BTreeMap::new(),
            heads: BTreeMap::new(),
            closed: vec![],
            conflicting: false,
            gaps: false,
            kept: None,
            rebuilding: false,
        }
    }

    /// Starts again from what was kept: give it the stored messages in their order, then ask `reaches`.
    pub fn resume(device: Device, known: &Checkpoint) -> Self {
        Self::empty(device, known.group, known.state)
    }

    pub fn device(&self) -> &Device {
        &self.device
    }
    /// How this device is named in the list.
    pub fn me(&self) -> Digest {
        self.me
    }
    pub fn group(&self) -> Digest {
        self.group
    }
    /// False until the list that this device was told to trust has arrived.
    pub fn joined(&self) -> bool {
        self.anchor.is_none()
    }
    /// Something was signed that cannot be true. The owner has to look before the devices change.
    pub fn conflicting(&self) -> bool {
        self.conflicting
    }

    fn current(&self) -> Result<&(Digest, State)> {
        self.states.last().filter(|_| self.joined()).ok_or(SyncError::Missing)
    }

    pub fn members(&self) -> Result<impl Iterator<Item = (&Digest, &Member)>> {
        Ok(self.current()?.1.members.iter())
    }
    /// `None`: not in the list, or no longer.
    pub fn role(&self) -> Result<Option<Role>> {
        Ok(self.current()?.1.role(&self.me))
    }

    /// Whether the Secret Key let this device in, and not another device.
    pub fn came_alone(&self, device: &Digest) -> bool {
        let first = self.states.iter().position(|(_, s)| s.members.contains_key(device));
        first.and_then(|i| i.checked_sub(1).map(|b| (&self.states[b].1, &self.states[i].1))).is_some_and(|(before, s)| before.role(&s.author) == Some(Role::Spare))
    }

    /// Whether this device was ever in the list. Those that were removed never come back.
    pub fn knew(&self, device: &Digest) -> bool {
        self.known.contains(device)
    }

    /// A list that another device of the same owner can start from: the one that this one waits for, or the first.
    pub fn start(&self) -> Result<Digest> {
        self.anchor.or(self.states.first().map(|(d, _)| *d)).ok_or(SyncError::Missing)
    }

    /// The newest list. Whoever starts from it notices if the server shows an older one.
    pub fn list(&self) -> Result<Digest> {
        self.current().map(|(d, _)| *d)
    }

    /// Each item with the versions that nothing replaced, also deleted ones. More than one is a conflict,
    /// unless all say the same.
    pub fn items(&self) -> Result<impl Iterator<Item = (&ItemId, &[Version])>> {
        self.current()?;
        let note = tidy::place(&self.group);
        Ok(self.heads.iter().filter(move |(item, _)| **item != note).map(|(item, v)| (item, &v[..])))
    }

    /// The owner has looked, and trusts the devices that are in the list now.
    pub fn settle(&mut self) {
        self.conflicting = false;
    }

    pub(crate) fn has(&self, commit: &Digest) -> bool {
        self.commits.contains_key(commit)
    }

    /// Whether it could open everything from the first list on.
    pub(crate) fn read_all(&self) -> bool {
        self.epochs.contains_key(&1) && self.closed.is_empty()
    }

    /// Goes on being so after a restart.
    pub(crate) fn distrust(&mut self, conflicting: bool) {
        self.conflicting |= conflicting;
    }

    pub(crate) fn marks(&self) -> Vec<Mark> {
        let mark = |(device, c): (&Digest, &Chain)| Some(Mark { device: *device, count: c.count, last: c.last? });
        self.chains.iter().filter_map(mark).collect()
    }

    /// How many commits this device has made, and the last one.
    pub(crate) fn mine(&self) -> (u64, Option<Digest>) {
        self.chains.get(&self.me).map_or((0, None), |c| (c.count, c.last))
    }

    /// Before anything has come, the list to wait for is all there is to know. Later it is the newest.
    pub(crate) fn awaited(&self) -> Result<Digest> {
        self.anchor.map_or_else(|| self.current().map(|(d, _)| *d), Ok)
    }

    pub fn checkpoint(&self) -> Result<Checkpoint> {
        Ok(Checkpoint { group: self.group, state: self.awaited()?, marks: self.marks() })
    }

    /// `Missing` if this is less than was once accepted, `Conflicting` if it is something else.
    pub fn reaches(&self, known: &Checkpoint) -> Result<()> {
        if known.group != self.group {
            return Err(SyncError::Conflicting);
        }
        if !self.joined() || !self.states.iter().any(|(d, _)| *d == known.state) {
            return Err(SyncError::Missing);
        }
        self.include(&known.marks)
    }

    /// Whether all that someone else had accepted is accepted here too.
    pub(crate) fn include(&self, marks: &[Mark]) -> Result<()> {
        let mut missing = false;
        for m in marks {
            match self.chains.get(&m.device).filter(|c| m.count <= c.count).map(|c| c.known.get(&m.count)) {
                None => missing = true,
                // Gone when the others were tidied. Who did that had compared it.
                Some(None) => {}
                Some(Some(d)) if *d == m.last => {}
                Some(Some(_)) => return Err(SyncError::Conflicting),
            }
        }
        if missing { Err(SyncError::Missing) } else { Ok(()) }
    }

    /// Checks one message against everything accepted so far. Changes nothing unless it is right.
    pub fn receive(&mut self, message: &[u8]) -> Result<Received> {
        let e = Envelope::read(message)?;
        let result = match e.kind {
            Kind::State => self.receive_state(&e),
            Kind::Commit => self.receive_commit(&e),
            Kind::Package => self.receive_package(&e),
        };
        self.conflicting |= result == Err(SyncError::Conflicting);
        result
    }

    pub(crate) fn receive_state(&mut self, e: &Envelope<'_>) -> Result<Received> {
        if self.states.iter().any(|(d, _)| *d == e.digest) {
            return Ok(Received::Nothing);
        }
        let s = State::decode(e.body).map_err(refused)?;
        if s.group != self.group || s.number == 0 || (s.number == 1) != s.previous.is_none() {
            return Err(SyncError::Refused);
        }
        let place = usize::try_from(s.number - 1).map_err(|_| SyncError::Refused)?;
        if place > self.states.len() {
            return Err(SyncError::Missing);
        }
        let before = place.checked_sub(1).map(|i| &self.states[i]);
        // The first list is signed by its only member, which proves nothing: the anchor does.
        let allowed = before.map_or(&s, |(_, b)| b);
        let author = allowed.members.get(&s.author).filter(|m| matches!(m.role, Role::Manage | Role::Spare)).ok_or(SyncError::Refused)?;
        if s.previous != before.map(|(d, _)| *d) {
            return Err(SyncError::Refused);
        }
        e.verify(&author.keys.sign)?;
        if place < self.states.len() {
            // Two different lists after the same one, both signed by a device that may.
            return Err(SyncError::Conflicting);
        }
        // Whoever signs stays in charge, so there is always someone who can go on.
        let begins = || s.role(&s.author) == Some(Role::Manage) && s.members.len() == 1 && s.seen.is_empty();
        if !before.map_or_else(begins, |(_, b)| s.follows(b)) {
            return Err(SyncError::Refused);
        }
        if let Some((_, b)) = before {
            if s.members.keys().any(|d| self.known.contains(d) && !b.members.contains_key(d)) {
                return Err(SyncError::Refused);
            }
            // What a device may read is settled when it comes, and only by its coming.
            if s.members.iter().any(|(d, m)| b.members.get(d).is_some_and(|old| old.since != m.since)) {
                return Err(SyncError::Refused);
            }
            if !self.rebuilding {
                self.include(&s.seen)?;
            }
            // What a removed device wrote counts up to here and not beyond, for everybody.
            for (device, chain) in &self.chains {
                let counted = s.seen.iter().find(|m| m.device == *device).map_or(0, |m| m.count);
                if s.role(device) < Some(Role::Write) && chain.count != counted {
                    return Err(SyncError::Conflicting);
                }
            }
        }
        // Right, but the devices stay as they are until the owner has looked. Then it can be received again.
        if self.conflicting {
            return Err(SyncError::Conflicting);
        }
        self.known.extend(s.members.keys());
        if self.anchor == Some(e.digest) {
            self.anchor = None;
        }
        self.states.push((e.digest, s));
        Ok(Received::New)
    }

    /// The number of a list that was accepted.
    pub(crate) fn number(&self, state: &Digest) -> Result<u64> {
        self.states.iter().find(|(d, _)| d == state).map(|(_, s)| s.number).ok_or(SyncError::Missing)
    }

    pub(crate) fn state(&self, number: u64) -> &State {
        &self.states[number as usize - 1].1
    }

    pub(crate) fn receive_package(&mut self, e: &Envelope<'_>) -> Result<Received> {
        let p = Package::decode(e.body).map_err(refused)?;
        if p.group != self.group {
            return Err(SyncError::Refused);
        }
        if p.to != self.me {
            return Ok(Received::Nothing);
        }
        let number = self.number(&p.state)?;
        let keys = p.open(&self.device.open).map_err(refused)?;
        // Anyone can seal something to this device. Only the keys that the signed lists name are taken.
        let right = |(n, k): (&u64, &Key<EpochKey>)| (1..=number).contains(n) && epoch_check(k, &self.group, *n) == self.state(*n).check;
        let since = self.state(number).members.get(&self.me).ok_or(SyncError::Refused)?.since;
        let complete = (since..=number).all(|n| n == number || self.epochs.contains_key(&n) || keys.contains_key(&n));
        if !keys.contains_key(&number) || !keys.iter().all(right) || !complete {
            return Err(SyncError::Refused);
        }
        if keys.keys().all(|n| self.epochs.contains_key(n)) {
            return Ok(Received::Nothing);
        }
        // Everything that can be opened now is opened before anything is taken.
        let mut opened = Vec::new();
        for c in &self.closed {
            if let Some(k) = keys.get(&c.state) {
                let changes = c.header.open(&commit_key(k, &self.group, c.state), &c.sealed).map_err(refused)?;
                opened.push((c.digest, c.header.device, c.state, changes));
            }
        }
        self.epochs.extend(keys);
        // The rest was not meant for this device.
        self.closed.clear();
        for (digest, author, list, changes) in opened {
            self.apply(digest, author, list, changes);
        }
        Ok(Received::New)
    }

    fn receive_commit(&mut self, e: &Envelope<'_>) -> Result<Received> {
        if self.commits.contains_key(&e.digest) {
            return Ok(Received::Nothing);
        }
        let (h, sealed) = Header::decode(e.body).map_err(refused)?;
        if h.group != self.group {
            return Err(SyncError::Refused);
        }
        let number = self.number(&h.state)?;
        let author = self.state(number).members.get(&h.device).filter(|m| m.role >= Role::Write).ok_or(SyncError::Refused)?;
        e.verify(&author.keys.sign)?;

        // Removed since, or not allowed to write for a while. That list said which of its commits count, and
        // those were all there when the list was accepted. Being allowed again brings none of the others back.
        if self.states[number as usize - 1..].iter().any(|(_, s)| s.role(&h.device) < Some(Role::Write)) {
            return Err(SyncError::Refused);
        }
        let chain = self.chains.get(&h.device);
        let (count, last) = chain.map_or((0, None), |c| (c.count, c.last.as_ref()));
        if h.count <= count {
            // Another commit is known under this number.
            return Err(SyncError::Conflicting);
        }
        if h.count > count + 1 {
            return Err(SyncError::Missing);
        }
        if h.previous.as_ref() != last {
            return Err(SyncError::Conflicting);
        }
        if chain.is_some_and(|c| c.state > number) || h.seen.iter().any(|m| m.device == h.device) {
            return Err(SyncError::Refused);
        }
        self.include(&h.seen)?;

        let changes = match self.epochs.get(&number) {
            Some(k) => Some(h.open(&commit_key(k, &self.group, number), &sealed).map_err(refused)?),
            // Its keys were meant for this device too, so they must still come.
            None if self.state(number).role(&self.me).is_some() => return Err(SyncError::Missing),
            None => None,
        };
        // With gaps, one that is not known was let go of, and then everything in it had been replaced before.
        if !self.gaps && changes.iter().flatten().flat_map(|c| &c.replaces).any(|v| !self.commits.contains_key(&v.commit)) {
            return Err(SyncError::Refused);
        }

        self.chains.entry(h.device).or_default().push(e.digest, number);
        self.commits.insert(e.digest, (h.device, h.count));
        match changes {
            Some(changes) => {
                let note = self.note_in(number, &h.device, &changes);
                self.apply(e.digest, h.device, number, changes);
                self.noted(e.digest, note);
            }
            None if self.epochs.is_empty() => self.closed.push(Closed { digest: e.digest, header: h, sealed, state: number }),
            None => {}
        }
        Ok(Received::New)
    }

    /// A version counts until something replaces it. What replaces it can only come after it, so everybody ends
    /// with the same, whatever came in between.
    pub(crate) fn apply(&mut self, commit: Digest, author: Digest, list: u64, changes: Vec<Change>) {
        for (index, c) in changes.into_iter().enumerate() {
            let id = VersionId { commit, index: index as u64 };
            let heads = self.heads.entry(c.item).or_default();
            heads.retain(|v| !c.replaces.contains(&v.id));
            heads.push(Version { id, author, list, content: c.content });
            heads.sort_by_key(|v| v.id);
        }
    }

    /// Makes one signed message of these edits. It counts, here too, only once it is given to `receive`:
    /// do that when the server has put it in its place. Until then keep it, and send the same bytes again.
    /// If the server had something new instead, throw it away, receive the new, and make another.
    pub fn commit(&self, rng: &dyn Entropy, edits: &[Edit<'_>]) -> Result<Vec<u8>> {
        let (state, s) = self.current()?;
        if s.role(&self.me) < Some(Role::Write) {
            return Err(SyncError::NotAllowed);
        }
        if edits.len() > limits::CHANGE_COUNT || edits.iter().any(|e| e.replaces.len() > limits::REPLACES) {
            return Err(SyncError::Vault(VaultError::ResourceLimit));
        }
        if edits.is_empty() || edits.iter().flat_map(|e| &e.replaces).any(|v| !self.commits.contains_key(&v.commit)) {
            return Err(SyncError::Refused);
        }
        let key = self.epochs.get(&s.number).ok_or(SyncError::Missing)?;
        let sorted: Vec<Vec<VersionId>> = edits.iter().map(|e| e.replaces.iter().copied().collect::<BTreeSet<_>>().into_iter().collect()).collect();
        let changes = encode_changes(edits.iter().zip(&sorted).map(|(e, r)| (e.item, &r[..], e.content)));
        let mine = self.chains.get(&self.me);
        let header = Header {
            group: self.group,
            state: *state,
            device: self.me,
            count: mine.map_or(0, |c| c.count) + 1,
            previous: mine.and_then(|c| c.last),
            seen: self.marks().into_iter().filter(|m| m.device != self.me).collect(),
        };
        let body = header.seal(rng, &commit_key(key, &self.group, s.number), &changes).map_err(SyncError::Vault)?;
        envelope(Kind::Commit, &body, Some(&self.device.sign))
    }

    /// Writes every current version again under the newest key, so that those who joined from now on can read
    /// it. Conflicts stay conflicts. Each message must be received before the next is made.
    pub fn reissue(&self, rng: &dyn Entropy, items: &[ItemId]) -> Result<Vec<u8>> {
        let versions = items.iter().flat_map(|i| self.heads.get(i).into_iter().flatten().map(|v| (*i, v)));
        let edits: Vec<_> = versions.map(|(item, v)| Edit { item, replaces: vec![v.id], content: v.content.as_ref().map(|c| &c[..]) }).collect();
        self.commit(rng, &edits)
    }

    /// Shows a code for a new device to read.
    pub fn invite(&self, rng: &dyn Entropy) -> Result<Invitation> {
        self.may_manage(false)?;
        Invitation::new(rng, Guest::Device, self.group, self.current()?.0)
    }

    /// The same for another person. A device of the same owner refuses this code, and the other way round.
    pub fn invite_person(&self, rng: &dyn Entropy) -> Result<Invitation> {
        self.may_manage(false)?;
        Invitation::new(rng, Guest::Person, self.group, self.current()?.0)
    }

    fn may_manage(&self, spare: bool) -> Result<()> {
        let role = self.role()?;
        if role != Some(Role::Manage) && !(spare && role == Some(Role::Spare)) {
            return Err(SyncError::NotAllowed);
        }
        if self.conflicting { Err(SyncError::Conflicting) } else { Ok(()) }
    }

    /// Makes a new list of devices with a new key, which goes only to those in it. A removed device cannot read
    /// anything written from then on. What it could read before, it may have kept.
    ///
    /// The list comes first in the result, then one package for each device. All must take their place on the
    /// server together, or none. As with `commit`, nothing counts until it is received.
    pub fn change(&self, rng: &dyn Entropy, members: Vec<(PublicKeys, Role)>, history: History) -> Result<Vec<Vec<u8>>> {
        self.may_manage(true)?;
        let (previous, s) = self.current()?;
        let count = members.len();
        let number = s.number + 1;
        let mine = s.members.get(&self.me).map_or(number, |m| m.since);
        let since = if history == History::All { mine } else { number };
        let member = |(keys, role): (PublicKeys, Role)| {
            let id = keys.id();
            (id, Member { keys, role, since: s.members.get(&id).map_or(since, |m| m.since) })
        };
        let members: BTreeMap<_, _> = members.into_iter().map(member).collect();
        let back = members.keys().any(|d| self.known.contains(d) && !s.members.contains_key(d));
        if members.len() != count || back {
            return Err(SyncError::NotAllowed);
        }
        if count > limits::DEVICES {
            return Err(SyncError::Vault(VaultError::ResourceLimit));
        }
        let key = Key::generate(rng).map_err(SyncError::Vault)?;
        let check = epoch_check(&key, &self.group, number);
        let next = State { group: self.group, number, previous: Some(*previous), author: self.me, check, seen: self.marks(), members };
        if !next.follows(s) {
            return Err(SyncError::NotAllowed);
        }
        let message = envelope(Kind::State, &next.encode(), Some(&self.device.sign))?;
        let digest = Envelope::read(&message)?.digest;
        let mut out = vec![message];
        for (id, m) in &next.members {
            // Those who were here have the earlier keys already.
            let from = if s.members.contains_key(id) { number } else { m.since };
            let earlier = (from..number).map(|n| self.epochs.get(&n).map(|k| (n, k)).ok_or(SyncError::Missing));
            let keys = earlier.chain([Ok((number, &key))]).collect::<Result<Vec<_>>>()?;
            out.push(Package::seal(rng, (self.group, digest), &m.keys, keys.into_iter())?);
        }
        Ok(out)
    }
}
