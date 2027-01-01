//! One device and its server: what to ask next, and what an answer means. No I/O here either.
//!
//! The server keeps one row of messages, and this device has the first `count` of them. Whatever it wants to
//! add has a fixed place in that row. Either it stands there in the end or something else does, so there is
//! never a doubt whether to send the same again or to make another.
//!
//! After every call that changes something: append `fresh` to the stored messages, force that to disk, and
//! only then replace the stored record. Send nothing before both are done. If `whole` has something, it takes
//! the place of all stored messages, under another name, and the new record says under which.
//!
//! Every message keeps its place for ever, also when earlier ones are let go of (see `tidy`).

use crate::wire::{Envelope, Kind, Package, State};
use crate::*;
use std::collections::{BTreeMap, BTreeSet};
use vault_format::cbor::Reader;

/// To `/v1/{group}?at={at}{more}`, with `pass` as the bearer token.
#[derive(Clone)]
pub struct Request {
    pub group: String,
    pub at: u64,
    pub more: String,
    pub pass: Zeroizing<String>,
    pub send: Option<Post>,
}

#[derive(Clone)]
pub struct Post {
    /// For the header `x-access`, if this changes who is let in.
    pub access: Option<String>,
    pub body: Vec<u8>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Outcome {
    /// Ask again now: there may be more, or something waits to be sent.
    More,
    /// Nothing new, and nothing to send. The server may still hold something back.
    Quiet,
    /// Too busy, or broken. Ask again later.
    Later,
    /// The server knows no such group.
    Unknown,
    /// The server does not let this device in, or not to do this. It was removed, or the server lies.
    Shut,
    /// The server has no room for more.
    Full,
}

/// A message and its place.
pub type Placed = (u64, Vec<u8>);

/// What the server kept of the time that this device has missed, until all of it is here.
struct Away {
    /// The place of the note that says what still counts.
    base: u64,
    next: u64,
    kept: Vec<Placed>,
    /// What came after the note.
    later: Vec<Placed>,
}

pub struct Client {
    replica: Replica,
    ledger: Ledger,
    /// Waits for the place `count`.
    outbox: Vec<Vec<u8>>,
    count: u64,
    /// Places of messages that nobody can accept. A device that may write can put anything there.
    skipped: BTreeSet<u64>,
    fresh: Vec<Vec<u8>>,
    /// The server had something at the place of the outbox.
    behind: bool,
    /// The owner has looked at what is at this place.
    looked: Option<u64>,
    /// Of the stored messages up to this place only those are left that count. It is that of a note, or 0.
    base: u64,
    /// The place and the length of each commit that the server still has.
    places: BTreeMap<Digest, (u64, usize)>,
    /// The note at this place lets go of messages that are still stored here.
    untidy: Option<(u64, Digest)>,
    whole: Option<Vec<Placed>>,
    away: Option<Away>,
    /// What the server last said of itself. It may lie, but then only fails to keep what it was given.
    able: BTreeSet<Digest>,
    room: Option<Room>,
    full: bool,
    /// The server is from before changes could be let go of.
    plain: bool,
}

/// In bytes.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Room {
    pub used: u64,
    pub max: u64,
}

/// How an answer begins that tells the places. Any other begins with the length of a message, which is less.
const WITH_PLACES: [u8; 4] = *b"GLS2";
/// Not worth the trouble for less: every device that is behind has to get everything again that still counts.
const WORTH: usize = 256 * 1024;

struct Answer<'a> {
    base: u64,
    room: Room,
    able: BTreeSet<Digest>,
    messages: Vec<(u64, &'a [u8])>,
}

impl<'a> Answer<'a> {
    fn read(body: &'a [u8]) -> Result<Option<Self>> {
        let Some(mut rest) = body.strip_prefix(&WITH_PLACES) else {
            return Ok(None);
        };
        fn number(rest: &mut &[u8]) -> Result<u64> {
            let (n, after) = rest.split_first_chunk::<4>().ok_or(SyncError::Refused)?;
            *rest = after;
            Ok(u32::from_be_bytes(*n).into())
        }
        let (base, _count, used, max, devices) = (number(&mut rest)?, number(&mut rest)?, number(&mut rest)?, number(&mut rest)?, number(&mut rest)?);
        let mut able = BTreeSet::new();
        for _ in 0..devices {
            let (one, after) = rest.split_first_chunk::<32>().ok_or(SyncError::Refused)?;
            able.insert(Digest(*one));
            rest = after;
        }
        let mut messages = Vec::new();
        while !rest.is_empty() {
            let (place, size) = (number(&mut rest)?, number(&mut rest)?);
            let (message, after) = rest.split_at_checked(size as usize).ok_or(SyncError::Refused)?;
            if messages.last().is_some_and(|(before, _)| *before >= place) {
                return Err(SyncError::Refused);
            }
            messages.push((place, message));
            rest = after;
        }
        Ok(Some(Self { base, room: Room { used, max }, able, messages }))
    }
}

pub(crate) fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn frames(messages: &[Vec<u8>]) -> Vec<u8> {
    messages.iter().flat_map(|m| [&(m.len() as u32).to_be_bytes()[..], m].concat()).collect()
}

fn unframe(mut body: &[u8]) -> Result<Vec<&[u8]>> {
    let mut messages = Vec::new();
    while !body.is_empty() {
        let (size, rest) = body.split_first_chunk::<4>().ok_or(SyncError::Refused)?;
        let (message, rest) = rest.split_at_checked(u32::from_be_bytes(*size) as usize).ok_or(SyncError::Refused)?;
        messages.push(message);
        body = rest;
    }
    Ok(messages)
}

/// Who the server lets in once this list counts.
fn access(messages: &[Vec<u8>]) -> Result<Option<String>> {
    let Some(first) = messages.first().map(|m| Envelope::read(m)).transpose()?.filter(|e| e.kind == Kind::State) else {
        return Ok(None);
    };
    let list = State::decode(first.body).map_err(refused)?;
    let one = |m: &Member| {
        let may = match m.role {
            Role::Read => 'r',
            Role::Write => 'w',
            Role::Manage | Role::Spare => 'm',
        };
        format!("{may}:{}", hex(&m.keys.access.0))
    };
    Ok(Some(list.members.values().map(one).collect::<Vec<_>>().join(",")))
}

impl Client {
    fn new(replica: Replica, vault: vault_types::VaultId, outbox: Vec<Vec<u8>>) -> Self {
        let ledger = Ledger::new(&replica, vault);
        Self {
            replica,
            ledger,
            outbox,
            count: 0,
            skipped: BTreeSet::new(),
            fresh: vec![],
            behind: false,
            looked: None,
            base: 0,
            places: BTreeMap::new(),
            untidy: None,
            whole: None,
            away: None,
            able: BTreeSet::new(),
            room: None,
            full: false,
            plain: false,
        }
    }

    pub fn found(rng: &dyn Entropy, device: Device, vault: vault_types::VaultId) -> Result<Self> {
        let (replica, messages) = Replica::found(rng, device)?;
        Ok(Self::new(replica, vault, messages))
    }

    /// With the replica that `Joining` ended with.
    pub fn join(replica: Replica, vault: vault_types::VaultId) -> Self {
        Self::new(replica, vault, vec![])
    }

    /// A group that another device of the same owner has told of: `list` is from `Replica::start` there.
    pub fn enter(device: Device, group: Digest, list: Digest, vault: vault_types::VaultId) -> Self {
        Self::new(Replica::empty(device, group, list), vault, vec![])
    }

    pub fn replica(&self) -> &Replica {
        &self.replica
    }

    /// What the server needs to know with a note: the places of the commits that it has to keep.
    fn keep(&self) -> Result<Option<Vec<u64>>> {
        let [message] = &self.outbox[..] else {
            return Ok(None);
        };
        let Some(keeps) = self.replica.keeps(message)? else {
            return Ok(None);
        };
        let mut places = keeps.iter().map(|d| self.places.get(d).map(|(place, _)| *place).ok_or(SyncError::Missing)).collect::<Result<Vec<_>>>()?;
        places.sort_unstable();
        Ok(Some(places))
    }

    /// The place of the next message that is needed.
    fn at(&self) -> u64 {
        self.away.as_ref().map_or(self.count, |a| a.next)
    }

    pub fn request(&self) -> Result<Request> {
        let mut more = if self.plain { String::new() } else { "&v=2".into() };
        let send = if self.behind || self.away.is_some() || self.outbox.is_empty() {
            None
        } else if let Some(places) = self.keep()? {
            more = format!("&keep={}", places.len());
            let places = places.iter().flat_map(|p| (*p as u32).to_be_bytes());
            Some(Post { access: None, body: places.chain(frames(&self.outbox)).collect() })
        } else {
            more.clear();
            Some(Post { access: access(&self.outbox)?, body: frames(&self.outbox) })
        };
        let pass = Zeroizing::new(hex(&*self.replica.device().access()));
        Ok(Request { group: hex(&self.replica.group().0), at: self.at(), more, pass, send })
    }

    /// The answer to `request`. An error means that the server sent something that cannot be right, and
    /// nothing after it was looked at: `Missing` if it left something out, `Conflicting` if the owner must
    /// look, `Unsupported` if this program is too old.
    pub fn answered(&mut self, request: &Request, status: u16, body: &[u8]) -> Result<Outcome> {
        if request.at != self.at() {
            return Err(SyncError::Refused);
        }
        match (status, &request.send) {
            (200, Some(_)) => {
                for m in std::mem::take(&mut self.outbox) {
                    self.replica.receive(&m)?;
                    self.store(m);
                }
                self.full = false;
                Ok(Outcome::More)
            }
            (200, None) => match Answer::read(body)? {
                Some(a) => self.take_placed(request.at, a),
                None => {
                    self.able.clear();
                    self.take(&unframe(body)?)
                }
            },
            (400, None) if !self.plain => {
                self.plain = true;
                Ok(Outcome::More)
            }
            (409, Some(_)) => {
                self.behind = true;
                Ok(Outcome::More)
            }
            (401 | 403, _) => Ok(Outcome::Shut),
            (404, _) => Ok(Outcome::Unknown),
            (507, _) => {
                // It is certain that it is not there. Out of the way, or nothing could ever be let go of.
                let commit = |m: &Vec<u8>| Envelope::read(m).is_ok_and(|e| e.kind == Kind::Commit);
                if self.outbox.first().is_some_and(commit) {
                    self.outbox.clear();
                    self.ledger.withdraw(&self.replica)?;
                }
                self.full = true;
                Ok(Outcome::Full)
            }
            (429 | 500..=599, _) => Ok(Outcome::Later),
            _ => Err(SyncError::Refused),
        }
    }

    fn store(&mut self, message: Vec<u8>) {
        self.placed(&message);
        self.fresh.push(message);
    }

    /// The message that was just looked at is at `count`.
    fn placed(&mut self, message: &[u8]) {
        if let Ok(e) = Envelope::read(message)
            && self.replica.has(&e.digest)
        {
            self.places.insert(e.digest, (self.count, message.len()));
            if self.replica.kept == Some(e.digest) {
                self.untidy = Some((self.count, e.digest));
                // What the server has let go of now.
                let needed = self.replica.needed();
                self.places.retain(|d, _| needed.contains(d));
            }
        }
        self.count += 1;
    }

    fn take_placed(&mut self, at: u64, a: Answer<'_>) -> Result<Outcome> {
        (self.able, self.room) = (a.able, Some(a.room));
        let mut messages = a.messages;
        if a.base > self.count {
            // Some of what this device has not seen is gone. Everything that still counts, from the first.
            if self.away.as_ref().is_none_or(|w| w.base != a.base) {
                self.away = Some(Away { base: a.base, next: 0, kept: vec![], later: vec![] });
                if at != 0 {
                    return Ok(Outcome::More);
                }
            }
            let away = self.away.as_mut().ok_or(SyncError::Refused)?;
            if messages.first().is_some_and(|(place, _)| *place < away.next) {
                return Err(SyncError::Refused);
            }
            let end = messages.last().map(|(place, _)| *place);
            let later = messages.split_off(messages.partition_point(|(place, _)| *place <= a.base));
            let own = |all: Vec<(u64, &[u8])>| all.into_iter().map(|(place, m)| (place, m.to_vec())).collect::<Vec<_>>();
            away.kept.extend(own(messages));
            away.later.extend(own(later));
            away.next = end.map_or(away.next, |last| last + 1);
            if away.next <= a.base {
                if end.is_none() {
                    self.away = None;
                    return Err(SyncError::Missing);
                }
                return Ok(Outcome::More);
            }
            let later = match self.return_from_away() {
                // Who came after the note gets its key only with what came after it too.
                Err(SyncError::Missing) if end.is_some() && self.away.is_some() => {
                    return Ok(Outcome::More);
                }
                // The next time it starts from the first again.
                Err(e) => {
                    self.away = None;
                    return Err(e);
                }
                Ok(later) => later,
            };
            if later.iter().zip(self.count..).any(|((place, _), expected)| *place != expected) {
                return Err(SyncError::Missing);
            }
            if !later.is_empty() {
                self.take(&later.iter().map(|(_, m)| &m[..]).collect::<Vec<_>>())?;
            }
            return Ok(Outcome::More);
        } else {
            self.away = None;
        }
        if messages.iter().zip(self.count..).any(|((place, _), expected)| *place != expected) {
            return Err(SyncError::Missing);
        }
        self.take(&messages.into_iter().map(|(_, m)| m).collect::<Vec<_>>())
    }

    /// Everything that the server kept is here. Returns what came after it, to be taken as always. `Missing`
    /// leaves all as it is.
    fn return_from_away(&mut self) -> Result<Vec<Placed>> {
        let Some(Away { base, kept, later, .. }) = &self.away else {
            return Ok(vec![]);
        };
        let base = *base;
        if kept.last().is_none_or(|(place, _)| *place != base) {
            return Err(SyncError::Refused);
        }
        let anchor = self.replica.awaited()?;
        let new = Replica::rebuild(self.replica.device().again()?, self.replica.group(), anchor, kept.iter().map(|(_, m)| &m[..]), later.iter().map(|(_, m)| &m[..]));
        let mut new = new?;
        let Some(Away { kept, later, .. }) = self.away.take() else {
            return Ok(vec![]);
        };
        let looked = self.looked == Some(self.count);
        // Since this device stopped, it can itself have added only what it still wanted to send.
        let sent = self.outbox.first().map(|m| Envelope::read(m)).transpose()?.map(|e| e.digest);
        let alone = match (self.replica.mine(), new.mine()) {
            (was, now) if was.0 == now.0 => true,
            (was, now) => now.0 == was.0 + 1 && now.1 == sent,
        };
        match new.succeeds(&self.replica).and(if alone { Ok(()) } else { Err(SyncError::Conflicting) }) {
            Ok(()) => {}
            Err(SyncError::Conflicting) if looked => new.settle(),
            Err(SyncError::Conflicting) => {
                self.replica.distrust(true);
                return Err(SyncError::Conflicting);
            }
            Err(e) => return Err(e),
        }
        self.replica = new;
        (self.base, self.count, self.behind, self.untidy) = (base, base + 1, false, None);
        self.skipped.clear();
        self.fresh.clear();
        self.find_places(&kept);
        self.whole = Some(kept);
        if !self.outbox.is_empty() {
            self.outbox.clear();
            self.ledger.withdraw(&self.replica)?;
        }
        Ok(later)
    }

    fn find_places(&mut self, kept: &[Placed]) {
        let needed = self.replica.needed();
        let one = |(place, m): &Placed| Envelope::read(m).ok().filter(|e| needed.contains(&e.digest)).map(|e| (e.digest, (*place, m.len())));
        self.places = kept.iter().filter_map(one).collect();
    }

    fn take(&mut self, messages: &[&[u8]]) -> Result<Outcome> {
        let Some(first) = messages.first() else {
            self.behind = false;
            return Ok(if self.outbox.is_empty() { Outcome::Quiet } else { Outcome::More });
        };
        // The place is taken, by the outbox itself if only the answer was lost.
        let ours = self.outbox.first().is_some_and(|m| m == first);
        for m in messages {
            match self.replica.receive(m) {
                Ok(_) => {}
                // It will never be right, and must not keep the others from going on.
                Err(SyncError::Refused) => _ = self.skipped.insert(self.count),
                Err(SyncError::Conflicting) if self.looked == Some(self.count) => {
                    self.skipped.insert(self.count);
                    self.replica.settle();
                }
                Err(e) => return Err(e),
            }
            self.store(m.to_vec());
            if !self.outbox.is_empty() {
                self.outbox.clear();
                self.behind = false;
                if !ours {
                    self.ledger.withdraw(&self.replica)?;
                }
            }
        }
        Ok(Outcome::More)
    }

    /// The owner has looked at the devices and trusts those in the list. What could not be true together
    /// with the rest is left out from now on.
    pub fn settle(&mut self) {
        self.replica.settle();
        self.looked = Some(self.count);
    }

    pub fn look(&mut self, local: &dyn Local) -> Result<Plan> {
        self.ledger.look(&self.replica, local)
    }

    /// On the way over a gap. What has come of it so far is not stored: after another start it is asked for again.
    pub fn catching_up(&self) -> bool {
        self.away.is_some()
    }

    /// Something else is still on its way. Go on with `request` first.
    pub fn busy(&self) -> bool {
        !self.outbox.is_empty()
    }

    fn free(&self) -> Result<()> {
        if self.busy() { Err(SyncError::NotAllowed) } else { Ok(()) }
    }

    /// Whether there is something to send now. One message may not have room for everything in the plan.
    pub fn send(&mut self, rng: &dyn Entropy, local: &dyn Local, plan: &Plan) -> Result<bool> {
        if !self.busy() {
            self.outbox.extend(self.ledger.next(rng, &self.replica, local, plan)?);
        }
        Ok(self.busy())
    }

    pub fn choose(&mut self, rng: &dyn Entropy, choice: Edit<'_>) -> Result<()> {
        self.free()?;
        self.outbox.push(self.ledger.choose(rng, &self.replica, choice)?);
        Ok(())
    }

    /// See `Replica::reissue`.
    pub fn reissue(&mut self, rng: &dyn Entropy, items: &[vault_types::ItemId]) -> Result<()> {
        self.free()?;
        self.outbox.push(self.ledger.reissue(rng, &self.replica, items)?);
        Ok(())
    }

    /// If the server has something new first, this is dropped: the owner decided it for another list.
    pub fn change(&mut self, rng: &dyn Entropy, members: Vec<(PublicKeys, Role)>, history: History) -> Result<()> {
        self.free()?;
        self.outbox = self.replica.change(rng, members, history)?;
        Ok(())
    }

    /// How much of what the server gives to this group is used. `None` if it has not said.
    pub fn room(&self) -> Option<Room> {
        self.room
    }

    /// The server had no room for the last message. Letting go of old ones comes first now.
    pub fn full(&self) -> bool {
        self.full
    }

    /// Makes the note that lets the server drop what nobody needs, if that is worth it and every device would
    /// understand. Whether there is something to send now. `may_move` says for the content of an item whether
    /// this device may write it again as it is: for some it matters who wrote them.
    pub fn tidy(&mut self, rng: &dyn Entropy, may_move: &dyn Fn(Option<&[u8]>) -> bool) -> Result<bool> {
        if self.busy() || self.behind || self.away.is_some() || !self.replica.may_tidy() {
            return Ok(false);
        }
        // An older program that is behind would find a gap. The spare is not a program.
        if self.replica.members()?.any(|(_, m)| m.role != Role::Spare && !self.able.contains(&m.keys.access)) {
            return Ok(false);
        }
        let Some(again) = self.worth(may_move)? else {
            return Ok(false);
        };
        self.outbox.push(self.ledger.tidy(rng, &self.replica, &again)?);
        Ok(true)
    }

    /// What to write again with the note, so that the commits with little in them can go as well. `None`: leave it.
    fn worth(&self, may_move: &dyn Fn(Option<&[u8]>) -> bool) -> Result<Option<Vec<VersionId>>> {
        let note = self.replica.note_length()? + 4096;
        let unread = self.replica.note_unread();
        let all: usize = self.places.values().map(|(_, size)| size).sum();
        let mut inside: BTreeMap<Digest, Vec<(VersionId, usize)>> = BTreeMap::new();
        for (id, length) in self.replica.lengths() {
            inside.entry(id.commit).or_default().push((id, length));
        }
        let useful: usize = inside.values().flatten().map(|(_, length)| length).sum();
        // Half of it or more would still not matter to a small group.
        let enough = if self.full { 1 } else { WORTH.max(all / 4) };
        if note > limits::CHANGES / 2 || !unread && all.saturating_sub(useful) < enough {
            return Ok(None);
        }
        let movable = self.replica.movable();
        let mut sparse = Vec::new();
        let mut left = 0;
        for (commit, versions) in &inside {
            let size = self.places.get(commit).map_or(0, |(_, size)| *size);
            let length: usize = versions.iter().map(|(_, length)| length).sum();
            let may = |id| movable.get(id).is_some_and(|(_, v)| may_move(v.content.as_ref().map(|c| &c[..])));
            if length * 2 < size && versions.iter().all(|(id, _)| may(id)) {
                sparse.push((length * 1000 / size, size, length, versions));
            } else if Some(*commit) != self.replica.kept {
                left += size;
            }
        }
        sparse.sort_by_key(|(part, ..)| *part);
        let (mut again, mut written) = (Vec::new(), note);
        for (_, size, length, versions) in sparse {
            // Each needs a little more than its content: its name, and that of what it replaces.
            let more = length + versions.len() * 64;
            if written + more < limits::CHANGES - 4096 && again.len() + versions.len() < limits::CHANGE_COUNT {
                again.extend(versions.iter().map(|(id, _)| *id));
                written += more;
            } else {
                left += size;
            }
        }
        // With the padding, the signature and what stands in front.
        let new = written + written / 8 + 8192;
        let won = all.saturating_sub(left + new);
        Ok((unread || won >= if self.full { 1 } else { WORTH.max(new) }).then_some(again))
    }

    /// Stored messages that nobody needs are still here. See `shrink`.
    pub fn untidy(&self) -> bool {
        self.untidy.is_some()
    }

    /// Given all stored messages in their order, lets go of the same ones as the server. Then `whole` has those
    /// that are left. They are read again first as after a restart, and if that does not give the same, all stay.
    pub fn shrink(&mut self, mut stored: impl FnMut() -> Option<Placed>) -> Result<()> {
        let Some((base, note)) = self.untidy.take() else {
            return Ok(());
        };
        let (mut before, mut later) = (Vec::new(), Vec::new());
        while let Some((place, m)) = stored().filter(|(place, _)| *place < self.count) {
            if place > base {
                later.push((place, m))
            } else if !self.skipped.contains(&place) {
                before.push((place, m))
            }
        }
        let Some(keeps) = before.last().map(|(_, m)| self.replica.keeps(m)).transpose()?.flatten() else {
            return Ok(());
        };
        let me = self.replica.me();
        before.retain(|(_, m)| {
            Envelope::read(m).is_ok_and(|e| match e.kind {
                Kind::State => true,
                Kind::Commit => e.digest == note || keeps.contains(&e.digest),
                Kind::Package => Package::decode(e.body).is_ok_and(|p| p.to == me),
            })
        });
        let again = || {
            let mut r = Replica::rebuild(
                self.replica.device().again()?,
                self.replica.group(),
                self.replica.awaited()?,
                before.iter().map(|(_, m)| &m[..]),
                later.iter().map(|(_, m)| &m[..]),
            )?;
            for (place, m) in &later {
                if !self.skipped.contains(place) {
                    r.receive(m)?;
                }
            }
            Ok::<_, SyncError>(r)
        };
        if again().is_ok_and(|r| r.equals(&self.replica)) {
            self.skipped.retain(|place| *place > base);
            self.base = base;
            before.append(&mut later);
            self.whole = Some(before);
        }
        Ok(())
    }

    /// Everything that is to be stored from now on, in place of what was. Only once. Write it under the name
    /// that belongs to `base`, before the record.
    pub fn whole(&mut self) -> Option<Vec<Placed>> {
        self.whole.take()
    }

    /// Names the set of stored messages that the record belongs to.
    pub fn base(&self) -> u64 {
        self.base
    }

    /// Messages to append to the stored ones. Only once: the next call has only what came after.
    pub fn fresh(&mut self) -> Vec<Vec<u8>> {
        std::mem::take(&mut self.fresh)
    }

    /// Everything else to keep. It has the keys of this device, so it must be sealed.
    pub fn record(&self) -> Result<Zeroizing<Vec<u8>>> {
        let mut w = Writer::default();
        w.map(10 + u64::from(self.base > 0)).f(0).u64(FORMAT).f(1).bytes(&self.replica.device().expose()).f(2).bytes(&self.replica.checkpoint()?.encode());
        w.f(3).bytes(&self.ledger.encode()).f(4).u64(self.count).f(5).array(self.skipped.len());
        for at in &self.skipped {
            w.u64(*at);
        }
        w.f(6).array(self.outbox.len());
        for m in &self.outbox {
            w.bytes(m);
        }
        w.f(7).u64(self.replica.conflicting().into()).f(8).u64(self.behind.into());
        w.f(9).array(self.looked.iter().len());
        if let Some(at) = self.looked {
            w.u64(at);
        }
        // Only if there is something to say: without it an earlier program can still read this.
        if self.base > 0 {
            w.f(10).u64(self.base);
        }
        Ok(w.finish())
    }

    /// `stored` gives the messages in their order. More of them than the record knows of are from a moment before
    /// a crash: cut them off, and they come again. None is asked for that the record does not know of.
    pub fn resume(record: &[u8], mut stored: impl FnMut() -> Option<Placed>) -> Result<Self> {
        let read = || {
            let mut r = Reader::new(record, usize::MAX)?;
            let fields = r.map_len(usize::MAX)?;
            if r.f(0)?.u64()? != FORMAT {
                return Err(VaultError::UnsupportedFormat);
            }
            let (device, checkpoint) = (r.f(1)?.bytes(usize::MAX)?, r.f(2)?.bytes(usize::MAX)?);
            let (ledger, count) = (r.f(3)?.bytes(usize::MAX)?, r.f(4)?.u64()?);
            let skipped = (0..r.f(5)?.array(usize::MAX)?).map(|_| r.u64()).collect::<Result<BTreeSet<_>, _>>()?;
            let outbox = (0..r.f(6)?.array(limits::DEVICES + 1)?).map(|_| Ok(r.bytes(limits::MESSAGE)?.to_vec())).collect::<Result<Vec<_>, _>>()?;
            let (conflicting, behind) = (r.f(7)?.u64()? != 0, r.f(8)?.u64()? != 0);
            let looked = if r.f(9)?.array(1)? == 1 { Some(r.u64()?) } else { None };
            let base = if fields == 11 { r.f(10)?.u64()? } else { 0 };
            r.end()?;
            if fields != 10 + usize::from(base > 0) || base > 0 && base >= count {
                return Err(VaultError::IntegrityFailure);
            }
            Ok((device, checkpoint, ledger, count, skipped, outbox, conflicting, behind, looked, base))
        };
        let (device, checkpoint, ledger, count, skipped, outbox, conflicting, behind, looked, base) = read().map_err(refused)?;
        let known = Checkpoint::decode(checkpoint)?;
        let device = Device::from_bytes(device)?;
        let mut c = Self::new(Replica::resume(device, &known), vault_types::VaultId([0; 16]), outbox);
        (c.ledger, c.skipped, c.behind, c.looked, c.base) = (Ledger::decode(ledger)?, skipped, behind, looked, base);
        let mut after = None;
        if base > 0 {
            let mut kept = Vec::new();
            while kept.last().is_none_or(|(place, _)| *place < base) {
                let next: Placed = stored().ok_or(SyncError::Missing)?;
                if kept.last().is_some_and(|(before, _)| *before >= next.0) {
                    return Err(SyncError::Missing);
                }
                kept.push(next);
            }
            if kept.last().is_none_or(|(place, _)| *place != base) {
                return Err(SyncError::Missing);
            }
            let later: Vec<Placed> = (base + 1..count).map_while(|_| stored()).collect();
            c.replica = Replica::rebuild(c.replica.device().again()?, known.group(), known.state(), kept.iter().map(|(_, m)| &m[..]), later.iter().map(|(_, m)| &m[..]))?;
            c.find_places(&kept);
            c.count = base + 1;
            after = Some(later.into_iter());
        }
        while c.count < count {
            let next = match &mut after {
                Some(later) => later.next(),
                None => stored(),
            };
            let (_, message) = next.filter(|(place, _)| *place == c.count).ok_or(SyncError::Missing)?;
            if !c.skipped.contains(&c.count) {
                c.replica.receive(&message)?;
            }
            c.placed(&message);
        }
        if c.replica.joined() {
            c.replica.reaches(&known)?;
        }
        c.replica.distrust(conflicting);
        Ok(c)
    }
}
