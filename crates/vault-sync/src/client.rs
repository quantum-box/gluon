//! One device and its server: what to ask next, and what an answer means. No I/O here either.
//!
//! The server keeps one row of messages, and this device has the first `count` of them. Whatever it wants to
//! add has a fixed place in that row. Either it stands there in the end or something else does, so there is
//! never a doubt whether to send the same again or to make another.
//!
//! After every call that changes something: append `fresh` to the stored messages, force that to disk, and
//! only then replace the stored record. Send nothing before both are done.

use crate::wire::{Envelope, Kind, State};
use crate::*;
use std::collections::BTreeSet;
use vault_format::cbor::Reader;

/// To `/v1/{group}?at={at}`, with `pass` as the bearer token.
pub struct Request {
    pub group: String,
    pub at: u64,
    pub pass: Zeroizing<String>,
    pub send: Option<Post>,
}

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
        Self { replica, ledger, outbox, count: 0, skipped: BTreeSet::new(), fresh: vec![], behind: false, looked: None }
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

    pub fn request(&self) -> Result<Request> {
        let send = match self.behind || self.outbox.is_empty() {
            true => None,
            false => Some(Post { access: access(&self.outbox)?, body: frames(&self.outbox) }),
        };
        let pass = Zeroizing::new(hex(&*self.replica.device().access()));
        Ok(Request { group: hex(&self.replica.group().0), at: self.count, pass, send })
    }

    /// The answer to `request`. An error means that the server sent something that cannot be right, and
    /// nothing after it was looked at: `Missing` if it left something out, `Conflicting` if the owner must
    /// look, `Unsupported` if this program is too old.
    pub fn answered(&mut self, request: &Request, status: u16, body: &[u8]) -> Result<Outcome> {
        if request.at != self.count {
            return Err(SyncError::Refused);
        }
        match (status, &request.send) {
            (200, Some(_)) => {
                for m in std::mem::take(&mut self.outbox) {
                    self.replica.receive(&m)?;
                    self.keep(m);
                }
                Ok(Outcome::More)
            }
            (200, None) => self.take(&unframe(body)?),
            (409, Some(_)) => {
                self.behind = true;
                Ok(Outcome::More)
            }
            (401 | 403, _) => Ok(Outcome::Shut),
            (404, _) => Ok(Outcome::Unknown),
            (507, _) => Ok(Outcome::Full),
            (429 | 500..=599, _) => Ok(Outcome::Later),
            _ => Err(SyncError::Refused),
        }
    }

    fn keep(&mut self, message: Vec<u8>) {
        self.fresh.push(message);
        self.count += 1;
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
            self.keep(m.to_vec());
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

    /// Messages to append to the stored ones. Only once: the next call has only what came after.
    pub fn fresh(&mut self) -> Vec<Vec<u8>> {
        std::mem::take(&mut self.fresh)
    }

    /// Everything else to keep. It has the keys of this device, so it must be sealed.
    pub fn record(&self) -> Result<Zeroizing<Vec<u8>>> {
        let mut w = Writer::default();
        w.map(10).f(0).u64(FORMAT).f(1).bytes(&self.replica.device().expose()).f(2).bytes(&self.replica.checkpoint()?.encode());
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
        Ok(w.finish())
    }

    /// `stored` gives the message at a place. More of them than the record knows of are from a moment before
    /// a crash: cut them off, and they come again.
    pub fn resume(record: &[u8], mut stored: impl FnMut(u64) -> Option<Vec<u8>>) -> Result<Self> {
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
            r.end()?;
            if fields != 10 {
                return Err(VaultError::IntegrityFailure);
            }
            Ok((device, checkpoint, ledger, count, skipped, outbox, conflicting, behind, looked))
        };
        let (device, checkpoint, ledger, count, skipped, outbox, conflicting, behind, looked) = read().map_err(refused)?;
        let known = Checkpoint::decode(checkpoint)?;
        let mut replica = Replica::resume(Device::from_bytes(device)?, &known);
        for at in 0..count {
            let message = stored(at).ok_or(SyncError::Missing)?;
            if !skipped.contains(&at) {
                replica.receive(&message)?;
            }
        }
        if replica.joined() {
            replica.reaches(&known)?;
        }
        replica.distrust(conflicting);
        Ok(Self { replica, ledger: Ledger::decode(ledger)?, outbox, count, skipped, fresh: vec![], behind, looked })
    }
}
