//! The bytes of the three kinds of message. Only the strict CBOR of `vault-format`: one value, one encoding.

use crate::*;
use std::collections::BTreeMap;
use vault_crypto::{CommitSeal, EpochCheck, EpochKey, Key, Usage};
use vault_format::{Sealed, cbor::Reader};
use vault_types::ItemId;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub(crate) enum Kind {
    /// The list of devices, and which came before it.
    State = 1,
    /// Changes to items by one device.
    Commit = 2,
    /// The keys of one or more epochs, sealed to one device.
    Package = 3,
}

impl Kind {
    fn context(self) -> &'static [u8] {
        match self {
            Self::State => b"gluon-sync-state",
            Self::Commit => b"gluon-sync-commit",
            Self::Package => b"gluon-sync-package",
        }
    }
}

/// A message taken apart. Nothing in it is confirmed yet.
pub(crate) struct Envelope<'a> {
    pub kind: Kind,
    pub body: &'a [u8],
    signature: &'a [u8],
    pub digest: Digest,
}

/// The numbers are signed too, so nobody can relabel a message.
fn signed(kind: Kind, body: &[u8]) -> Vec<u8> {
    let mut w = Writer::with_capacity(body.len() + 16);
    w.array(4).u64(FORMAT).u64(SUITE).u64(kind as u64).bytes(body);
    w.finish_public()
}

/// `by`: nobody signs a package. The key in it is confirmed by the signed list of devices.
pub(crate) fn envelope(kind: Kind, body: &[u8], by: Option<&SigningKey>) -> Result<Vec<u8>> {
    let signature = by.map(|k| k.sign(kind.context(), &signed(kind, body))).transpose().map_err(SyncError::Vault)?.unwrap_or_default();
    let mut w = Writer::with_capacity(body.len() + signature.len() + 32);
    w.map(5).f(0).u64(FORMAT).f(1).u64(SUITE).f(2).u64(kind as u64).f(3).bytes(body).f(4).bytes(&signature);
    Ok(w.finish_public())
}

impl<'a> Envelope<'a> {
    pub fn read(bytes: &'a [u8]) -> Result<Self> {
        let read = || {
            let mut r = Reader::new(bytes, limits::MESSAGE)?;
            // The numbers come first: what follows may look different in a later version.
            let fields = r.map_len(usize::MAX)?;
            if r.f(0)?.u64()? != FORMAT || r.f(1)?.u64()? != SUITE {
                return Err(VaultError::UnsupportedFormat);
            }
            let kind = match r.f(2)?.u64()? {
                1 => Kind::State,
                2 => Kind::Commit,
                3 => Kind::Package,
                _ => return Err(VaultError::UnsupportedFormat),
            };
            let body = r.f(3)?.bytes(limits::MESSAGE)?;
            let signature = r.f(4)?.bytes(SIGNATURE)?;
            r.end()?;
            if fields != 5 || (kind == Kind::Package) != signature.is_empty() {
                return Err(VaultError::IntegrityFailure);
            }
            Ok(Self { kind, body, signature, digest: hash("gluon-sync-message", &[bytes]) })
        };
        read().map_err(refused)
    }

    pub fn verify(&self, key: &VerifyingKey) -> Result<()> {
        key.verify(self.kind.context(), &signed(self.kind, self.body), self.signature).map_err(refused)
    }
}

/// How far the messages of one device are known: its last one, and how many there were.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Mark {
    pub device: Digest,
    pub count: u64,
    pub last: Digest,
}

pub(crate) fn write_marks(w: &mut Writer, marks: &[Mark]) {
    w.array(marks.len());
    for m in marks {
        w.array(3).bytes(&m.device.0).u64(m.count).bytes(&m.last.0);
    }
}

/// More than the devices of today: those that were removed stay in it.
const MARKS: usize = 1024;

pub(crate) fn read_marks(r: &mut Reader<'_>) -> Result<Vec<Mark>, VaultError> {
    let n = r.array(MARKS)?;
    let mut marks: Vec<Mark> = Vec::with_capacity(n);
    for _ in 0..n {
        three(r)?;
        let m = Mark { device: Digest(r.fixed()?), count: r.u64()?, last: Digest(r.fixed()?) };
        if m.count == 0 || marks.last().is_some_and(|p| p.device >= m.device) {
            return Err(VaultError::IntegrityFailure);
        }
        marks.push(m);
    }
    Ok(marks)
}

fn three(r: &mut Reader<'_>) -> Result<(), VaultError> {
    if r.array(3)? == 3 { Ok(()) } else { Err(VaultError::IntegrityFailure) }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
#[repr(u64)]
pub enum Role {
    /// No device at all, but keys in a box on the server, for the Secret Key and the password to open. It may
    /// add devices to the list, and nothing else (docs/adr/0012-start-anywhere.md).
    Spare = 0,
    Read = 1,
    Write = 2,
    /// May also change the list of devices.
    Manage = 3,
}

#[derive(Clone, PartialEq, Eq)]
pub struct Member {
    pub keys: PublicKeys,
    pub role: Role,
    /// The number of the first list whose key it gets. What was written before stays closed to it, and that
    /// it is so is signed, so nobody can hide the past from a device that should see it.
    pub since: u64,
}

/// Which devices belong together. Each one names the one before it, and is signed by a device that the one
/// before it allowed to.
pub(crate) struct State {
    pub group: Digest,
    pub number: u64,
    pub previous: Option<Digest>,
    pub author: Digest,
    /// Public proof of the key of this epoch, so that nobody can hand out another one.
    pub check: [u8; 32],
    /// What the author had accepted. For a device that is removed here, this is all that counts.
    pub seen: Vec<Mark>,
    pub members: BTreeMap<Digest, Member>,
}

impl State {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = Writer::default();
        w.map(7).f(0).bytes(&self.group.0).f(1).u64(self.number);
        w.f(2).bytes(self.previous.as_ref().map_or(&[], |d| &d.0)).f(3).bytes(&self.author.0).f(4).bytes(&self.check);
        write_marks(w.f(5), &self.seen);
        w.f(6).array(self.members.len());
        for m in self.members.values() {
            m.keys.write(w.array(3));
            w.u64(m.role as u64).u64(m.since);
        }
        w.finish_public()
    }

    pub fn decode(body: &[u8]) -> Result<Self, VaultError> {
        let mut r = Reader::new(body, limits::MESSAGE)?;
        r.map(7)?;
        let (group, number) = (Digest(r.f(0)?.fixed()?), r.f(1)?.u64()?);
        let previous = optional(r.f(2)?)?;
        let (author, check) = (Digest(r.f(3)?.fixed()?), r.f(4)?.fixed()?);
        let seen = read_marks(r.f(5)?)?;
        let mut members = BTreeMap::new();
        for _ in 0..r.f(6)?.array(limits::DEVICES)? {
            three(&mut r)?;
            let keys = PublicKeys::read(&mut r)?;
            let role = match r.u64()? {
                1 => Role::Read,
                2 => Role::Write,
                3 => Role::Manage,
                0 => Role::Spare,
                _ => return Err(VaultError::UnsupportedFormat),
            };
            let id = keys.id();
            if members.last_key_value().is_some_and(|(last, _)| *last >= id) {
                return Err(VaultError::IntegrityFailure);
            }
            let since = r.u64()?;
            if !(1..=number).contains(&since) {
                return Err(VaultError::IntegrityFailure);
            }
            members.insert(id, Member { keys, role, since });
        }
        r.end()?;
        Ok(Self { group, number, previous, author, check, seen, members })
    }

    pub fn role(&self, device: &Digest) -> Option<Role> {
        self.members.get(device).map(|m| m.role)
    }

    /// Whether the author may make this list out of the one before it.
    pub fn follows(&self, before: &Self) -> bool {
        match before.role(&self.author) {
            Some(Role::Manage) => self.role(&self.author) == Some(Role::Manage),
            // It adds devices, but no other spare, and changes nothing about those that are there.
            Some(Role::Spare) => {
                before.members.iter().all(|(d, m)| self.members.get(d) == Some(m))
                    && self.members.iter().all(|(d, m)| m.role != Role::Spare || before.members.contains_key(d))
            }
            _ => false,
        }
    }
}

impl PublicKeys {
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut w = Writer::default();
        self.write(&mut w);
        w.finish_public()
    }
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let read = || {
            let mut r = Reader::new(bytes, 16 * 1024)?;
            let keys = Self::read(&mut r)?;
            r.end()?;
            Ok(keys)
        };
        read().map_err(refused)
    }

    pub(crate) fn write(&self, w: &mut Writer) {
        w.array(3).bytes(self.sign.as_bytes()).bytes(self.deliver.as_bytes()).bytes(&self.access.0);
    }
    pub(crate) fn read(r: &mut Reader<'_>) -> Result<Self, VaultError> {
        three(r)?;
        Ok(Self {
            sign: VerifyingKey::from_bytes(r.bytes(VERIFYING_KEY)?)?,
            deliver: DeliveryKey::from_bytes(r.bytes(DELIVERY_KEY)?)?,
            access: Digest(r.fixed()?),
        })
    }
}

pub(crate) fn optional(r: &mut Reader<'_>) -> Result<Option<Digest>, VaultError> {
    match r.bytes(32)? {
        [] => Ok(None),
        d => Ok(Some(Digest(d.try_into().map_err(|_| VaultError::IntegrityFailure)?))),
    }
}

/// Names one version of one item: a message, and the place in it. Nobody can make another with the same name.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub struct VersionId {
    pub commit: Digest,
    pub index: u64,
}

pub(crate) struct Change {
    pub item: ItemId,
    pub replaces: Vec<VersionId>,
    /// `None`: deleted.
    pub content: Option<Zeroizing<Vec<u8>>>,
}

/// What the server sees of a commit.
#[derive(Clone)]
pub(crate) struct Header {
    pub group: Digest,
    pub state: Digest,
    pub device: Digest,
    /// Counts the commits of this device from 1.
    pub count: u64,
    pub previous: Option<Digest>,
    /// What this device had accepted from the others.
    pub seen: Vec<Mark>,
}

impl Header {
    fn write(&self, w: &mut Writer) {
        w.f(0).bytes(&self.group.0).f(1).bytes(&self.state.0).f(2).bytes(&self.device.0).f(3).u64(self.count);
        w.f(4).bytes(self.previous.as_ref().map_or(&[], |d| &d.0));
        write_marks(w.f(5), &self.seen);
    }

    fn context(&self) -> Vec<u8> {
        let mut w = Writer::default();
        w.map(6);
        self.write(&mut w);
        let mut out = Writer::default();
        out.array(4).text("gluon-sync-changes").u64(FORMAT).u64(SUITE).bytes(&w.finish());
        out.finish_public()
    }

    pub fn seal(&self, rng: &dyn Entropy, key: &Key<CommitSeal>, changes: &[u8]) -> Result<Vec<u8>, VaultError> {
        let sealed = key.seal(rng, &self.context(), &vault_format::pad_within(changes, limits::CHANGES)?)?;
        let mut w = Writer::with_capacity(sealed.ciphertext.len() + 1024);
        w.map(7);
        self.write(&mut w);
        w.f(6).array(3).bytes(&sealed.nonce).bytes(&sealed.commitment).bytes(&sealed.ciphertext);
        Ok(w.finish_public())
    }

    pub fn open(&self, key: &Key<CommitSeal>, sealed: &Sealed) -> Result<Vec<Change>, VaultError> {
        let plain = key.open(&self.context(), sealed)?;
        decode_changes(vault_format::unpad_within(&plain, limits::CHANGES)?)
    }

    pub fn decode(body: &[u8]) -> Result<(Self, Sealed), VaultError> {
        let mut r = Reader::new(body, limits::MESSAGE)?;
        r.map(7)?;
        let header = Self {
            group: Digest(r.f(0)?.fixed()?),
            state: Digest(r.f(1)?.fixed()?),
            device: Digest(r.f(2)?.fixed()?),
            count: r.f(3)?.u64()?,
            previous: optional(r.f(4)?)?,
            seen: read_marks(r.f(5)?)?,
        };
        three(r.f(6)?)?;
        let sealed = Sealed { nonce: r.fixed()?, commitment: r.fixed()?, ciphertext: r.bytes(limits::MESSAGE)?.to_vec() };
        r.end()?;
        if header.count == 0 || (header.count == 1) != header.previous.is_none() {
            return Err(VaultError::IntegrityFailure);
        }
        Ok((header, sealed))
    }
}

pub(crate) fn encode_changes<'a>(changes: impl ExactSizeIterator<Item = (ItemId, &'a [VersionId], Option<&'a [u8]>)>) -> Zeroizing<Vec<u8>> {
    let mut w = Writer::default();
    w.array(changes.len());
    for (item, replaces, content) in changes {
        w.array(3).bytes(&item.0).array(replaces.len());
        for v in replaces {
            w.array(2).bytes(&v.commit.0).u64(v.index);
        }
        // A list of none or one, so that deleted and empty are different.
        w.array(content.iter().len());
        if let Some(c) = content {
            w.bytes(c);
        }
    }
    w.finish()
}

fn decode_changes(plain: &[u8]) -> Result<Vec<Change>, VaultError> {
    let mut r = Reader::new(plain, limits::CHANGES)?;
    let n = r.array(limits::CHANGE_COUNT)?;
    let mut changes = Vec::with_capacity(n);
    for _ in 0..n {
        three(&mut r)?;
        let item = ItemId(r.fixed()?);
        let count = r.array(limits::REPLACES)?;
        let mut replaces: Vec<VersionId> = Vec::with_capacity(count);
        for _ in 0..count {
            if r.array(2)? != 2 {
                return Err(VaultError::IntegrityFailure);
            }
            let v = VersionId { commit: Digest(r.fixed()?), index: r.u64()? };
            if replaces.last().is_some_and(|p| *p >= v) {
                return Err(VaultError::IntegrityFailure);
            }
            replaces.push(v);
        }
        let content = match r.array(1)? {
            0 => None,
            _ => Some(Zeroizing::new(r.bytes(limits::CHANGES)?.to_vec())),
        };
        changes.push(Change { item, replaces, content });
    }
    r.end()?;
    Ok(changes)
}

pub(crate) struct Package {
    pub group: Digest,
    pub state: Digest,
    pub to: Digest,
    pub sealed: Vec<u8>,
}

/// Keys by the number of their list.
type Epochs = BTreeMap<u64, Key<EpochKey>>;

impl Package {
    fn info(group: &Digest, state: &Digest, to: &Digest) -> Vec<u8> {
        let mut w = Writer::default();
        w.array(6).text("gluon-sync-keys").u64(FORMAT).u64(SUITE).bytes(&group.0).bytes(&state.0).bytes(&to.0);
        w.finish_public()
    }

    pub fn seal<'a>(
        rng: &dyn Entropy,
        (group, state): (Digest, Digest),
        to: &PublicKeys,
        keys: impl ExactSizeIterator<Item = (u64, &'a Key<EpochKey>)>,
    ) -> Result<Vec<u8>> {
        let mut w = Writer::default();
        w.array(keys.len());
        for (number, key) in keys {
            w.array(2).u64(number).bytes(&*key.expose());
        }
        let id = to.id();
        let sealed = to.deliver.seal(rng, &Self::info(&group, &state, &id), &w.finish()).map_err(SyncError::Vault)?;
        let mut w = Writer::default();
        w.map(4).f(0).bytes(&group.0).f(1).bytes(&state.0).f(2).bytes(&id.0).f(3).bytes(&sealed);
        envelope(Kind::Package, &w.finish_public(), None)
    }

    pub fn decode(body: &[u8]) -> Result<Self, VaultError> {
        let mut r = Reader::new(body, limits::MESSAGE)?;
        r.map(4)?;
        let (group, state, to) = (Digest(r.f(0)?.fixed()?), Digest(r.f(1)?.fixed()?), Digest(r.f(2)?.fixed()?));
        let sealed = r.f(3)?.bytes(limits::MESSAGE)?.to_vec();
        r.end()?;
        Ok(Self { group, state, to, sealed })
    }

    pub fn open(&self, key: &OpeningKey) -> Result<Epochs, VaultError> {
        let plain = key.open(&Self::info(&self.group, &self.state, &self.to), &self.sealed)?;
        let mut r = Reader::new(&plain, limits::MESSAGE)?;
        let mut epochs = Epochs::new();
        for _ in 0..r.array(usize::MAX)? {
            if r.array(2)? != 2 {
                return Err(VaultError::IntegrityFailure);
            }
            let number = r.u64()?;
            if epochs.last_key_value().is_some_and(|(last, _)| *last >= number) {
                return Err(VaultError::IntegrityFailure);
            }
            epochs.insert(number, Key::from_bytes(&r.fixed::<32>()?)?);
        }
        r.end()?;
        Ok(epochs)
    }
}

fn derive_info(usage: &str, group: &Digest, number: u64) -> Vec<u8> {
    let mut w = Writer::default();
    w.array(6).text("gluon-sync-derive").u64(FORMAT).u64(SUITE).text(usage).bytes(&group.0).u64(number);
    w.finish_public()
}

pub(crate) fn epoch_check(key: &Key<EpochKey>, group: &Digest, number: u64) -> [u8; 32] {
    *key.derive::<EpochCheck>(&derive_info(EpochCheck::DERIVE, group, number)).expose()
}

pub(crate) fn commit_key(key: &Key<EpochKey>, group: &Digest, number: u64) -> Key<CommitSeal> {
    key.derive(&derive_info(CommitSeal::DERIVE, group, number))
}
