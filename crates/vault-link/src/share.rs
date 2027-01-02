//! Sharing single items with other people (docs/adr/0009-sharing.md).
//!
//! Three kinds of groups, all with the same rules as the one of the owner's own devices:
//! - The owner's own. Beside the items it has *notes*: whom the owner knows, and what is shared with them. So
//!   every device of the owner knows it, and nobody else.
//! - One for each person known. In it are the devices of both, and each side looks after its own. It has
//!   nothing but *offers*: the names of the groups of the items that one shares with the other.
//! - One for each shared item. Only its owner says who is in it.
//!
//! Nothing here remembers what is left to do. `tend` compares what is with what should be, and does the next
//! thing, on any device of the owner, as often as it is called.

use crate::*;
use vault_types::Digest;

/// People, and items in each direction with each of them. A trial, so few.
const PEOPLE: usize = 8;
const OFFERS: usize = 10;
const VAULTS: usize = 10;
const NAME: usize = 200;

/// Notes and offers begin with this, items with another byte, so an older program takes neither for an item.
const NOTE: u8 = 0x86;

/// Added to the number of a role.
const PROGRAMS: u64 = 4;

pub(crate) fn is_note(content: &[u8]) -> bool {
    content.first() == Some(&NOTE)
}

/// Someone whom the owner has met. Compared digits have shown that these are their devices.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Contact {
    pub group: Digest,
    /// As the owner calls them. They are not told.
    pub name: String,
    list: Digest,
    /// Their first device, on the side that showed the code. It still has to be let in.
    first: Vec<u8>,
}

/// An item of the owner that someone else has too.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Shared {
    pub item: ItemId,
    /// The group of the item. The same for everyone that it is shared with.
    pub group: Digest,
    pub contact: Digest,
    /// `Read` or `Write`. `None`: it is being taken back.
    pub role: Option<Role>,
    /// Their programs may use it too, if they allow it there.
    pub programs: bool,
    /// If it is a whole vault. Then `item` is the one with its name.
    vault: Option<String>,
    list: Digest,
}

/// An item that someone else shares with the owner.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Incoming {
    pub group: Digest,
    pub contact: Digest,
    /// Its name in the vault here. The one who shares it has no say in that, or they could write over another.
    pub item: ItemId,
    /// `None`: it has not arrived yet, or was taken back.
    pub role: Option<Role>,
    /// Its owner lets programs here use it.
    pub programs: bool,
    /// It is a whole vault. Then `item` is the one with its name.
    vault: bool,
}

/// A vault of the owner, or of someone else, with all that is in it. As `Shared` and `Incoming`.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct SharedVault {
    /// What `Shelf::place` says here of the items in it.
    pub place: String,
    pub group: Digest,
    pub contact: Digest,
    pub role: Option<Role>,
    pub programs: bool,
}

/// That an item or a vault came from someone else. It is in the own group before the item is, so that no device of the owner
/// ever takes it for an own one. Stays until that person is forgotten, also if they take the item back.
#[derive(Clone, PartialEq, Eq, Debug)]
struct Foreign {
    group: Digest,
    contact: Digest,
    vault: bool,
}

enum Note {
    Contact(Contact),
    Shared(Shared),
    Foreign(Foreign),
}

/// All of them that make sense.
struct Notes {
    contacts: BTreeMap<Digest, Contact>,
    shared: Vec<Shared>,
    foreign: Vec<Foreign>,
}

fn write_note(kind: u64, group: &Digest, list: &Digest, contact: &Digest, number: u64, rest: &[u8]) -> Zeroizing<Vec<u8>> {
    // Seven values would be another first byte, so the contact goes with the rest of what is inside.
    let mut inside = Writer::default();
    inside.array(2).bytes(&contact.0).bytes(rest);
    let mut w = Writer::default();
    w.array(6).u64(FORMAT).u64(kind).bytes(&group.0).bytes(&list.0).u64(number).bytes(&inside.finish());
    w.finish()
}

struct Parts<'a> {
    kind: u64,
    group: Digest,
    list: Digest,
    contact: Digest,
    number: u64,
    rest: &'a [u8],
}

fn read_note(content: &[u8]) -> Result<Parts<'_>, VaultError> {
    let mut r = Reader::new(content, limits::CHANGES)?;
    let count = r.array(6)?;
    if r.u64()? != FORMAT {
        return Err(VaultError::UnsupportedFormat);
    }
    let (kind, group, list, number) = (r.u64()?, Digest(r.fixed()?), Digest(r.fixed()?), r.u64()?);
    let inside = r.bytes(64 * 1024)?;
    r.end()?;
    let mut r = Reader::new(inside, 64 * 1024)?;
    let two = r.array(2)?;
    let (contact, rest) = (Digest(r.fixed()?), r.bytes(64 * 1024)?);
    r.end()?;
    if (count, two) != (6, 2) {
        return Err(VaultError::IntegrityFailure);
    }
    Ok(Parts { kind, group, list, contact, number, rest })
}

impl Contact {
    fn place(&self) -> ItemId {
        named("gluon-share-contact", &[&self.group.0])
    }
    fn write(&self) -> Zeroizing<Vec<u8>> {
        let mut w = Writer::default();
        w.array(2).text(&self.name).bytes(&self.first);
        write_note(1, &self.group, &self.list, &self.group, 0, &w.finish())
    }
}

impl Shared {
    fn place(&self) -> ItemId {
        named("gluon-share-item", &[&self.group.0, &self.contact.0])
    }
    /// The role and the programs each on their own, as either may be what was taken back.
    fn or_less(self, other: Self) -> Self {
        let programs = self.programs && other.programs;
        Self { programs, ..if other.role < self.role { other } else { self } }
    }
    fn write(&self) -> Zeroizing<Vec<u8>> {
        let role = match self.role {
            Some(Role::Read) => 1,
            Some(Role::Write) => 2,
            _ => 0,
        };
        let programs = if self.programs && role > 0 { PROGRAMS } else { 0 };
        match &self.vault {
            Some(place) => write_note(5, &self.group, &self.list, &self.contact, role + programs, place.as_bytes()),
            None => write_note(2, &self.group, &self.list, &self.contact, role + programs, &self.item.0),
        }
    }
}

impl Foreign {
    fn place(&self) -> ItemId {
        foreign_place(&self.group)
    }
    fn write(&self) -> Zeroizing<Vec<u8>> {
        write_note(if self.vault { 6 } else { 4 }, &self.group, &Digest([0; 32]), &self.contact, 0, &[])
    }
}

impl Note {
    fn read(content: &[u8]) -> Result<Self, VaultError> {
        let p = read_note(content)?;
        match p.kind {
            1 => {
                let mut r = Reader::new(p.rest, 64 * 1024)?;
                r.array(2)?;
                let (name, first) = (r.text(NAME)?.to_owned(), r.bytes(16 * 1024)?.to_vec());
                r.end()?;
                Ok(Self::Contact(Contact { group: p.group, name, list: p.list, first }))
            }
            2 | 5 => {
                let (role, programs) = match p.number {
                    0 => (None, false),
                    1 => (Some(Role::Read), false),
                    2 => (Some(Role::Write), false),
                    5 => (Some(Role::Read), true),
                    6 => (Some(Role::Write), true),
                    _ => return Err(VaultError::UnsupportedFormat),
                };
                let (item, vault) = if p.kind == 5 {
                    let place = std::str::from_utf8(p.rest).map_err(|_| VaultError::IntegrityFailure)?;
                    (vault_record(place), Some(place.to_owned()))
                } else {
                    (ItemId(p.rest.try_into().map_err(|_| VaultError::IntegrityFailure)?), None)
                };
                Ok(Self::Shared(Shared { item, group: p.group, contact: p.contact, role, programs, vault, list: p.list }))
            }
            4 | 6 => Ok(Self::Foreign(Foreign { group: p.group, contact: p.contact, vault: p.kind == 6 })),
            _ => Err(VaultError::UnsupportedFormat),
        }
    }
}

fn foreign_place(group: &Digest) -> ItemId {
    named("gluon-share-foreign", &[&group.0])
}
fn offer_place(group: &Digest) -> ItemId {
    named("gluon-share-offer", &[&group.0])
}
fn write_offer(group: &Digest, list: &Digest, programs: bool, vault: bool) -> Zeroizing<Vec<u8>> {
    write_note(if vault { 7 } else { 3 }, group, list, &Digest([0; 32]), programs.into(), &[])
}
fn scope(own: &Link, item: ItemId, place: Option<&str>, group: &Digest, ours: bool) -> Scope {
    match place {
        Some(place) => Scope::Vault { place: place.into(), group: *group, own: own.replica().group(), ours, apart: BTreeSet::new() },
        None => Scope::Item { here: item, there: inside(group), ours },
    }
}
/// In its group every shared item has the same name for everybody, and so has the name of a shared vault.
pub(crate) fn inside(group: &Digest) -> ItemId {
    named("gluon-share-inside", &[&group.0])
}
/// In the vault of someone who got it. From the whole name of the group, so it cannot be made to be that of
/// an item that they have.
fn arrived_as(group: &Digest, vault: bool) -> ItemId {
    if vault { vault_record(&vaults::arrives_in(group)) } else { named("gluon-share-arrived", &[&group.0]) }
}

pub(crate) fn heads(link: &Link, item: ItemId) -> Result<Vec<Version>> {
    Ok(link.replica().items()?.find(|(i, _)| **i == item).map_or(vec![], |(_, v)| v.to_vec()))
}

type Members = Vec<(Digest, PublicKeys, Role)>;

fn members(link: &Link) -> Result<Members> {
    Ok(link.replica().members()?.map(|(id, m)| (*id, m.keys.clone(), m.role)).collect())
}

/// Those in the group of a person who are not, and never were, devices of the owner.
fn theirs(own: &Link, contact: &Link) -> Result<Members> {
    Ok(members(contact)?.into_iter().filter(|(id, ..)| !own.replica().knew(id)).collect())
}

/// Digits were compared on both sides, but nothing is kept yet.
pub struct Met {
    pub digits: String,
    link: Start,
    contact: Contact,
}

enum Start {
    Founded(Box<Client>),
    Joined(Box<Replica>),
}

/// The code for another person, while it is on the screen.
pub struct Greeting {
    invitation: Invitation,
    client: Box<Client>,
}

impl Greeting {
    pub fn code(&self) -> Zeroizing<Vec<u8>> {
        self.invitation.code()
    }
    pub fn places(&self) -> Places {
        self.invitation.places()
    }
    pub fn answer(self, rng: &dyn Entropy, request: &[u8]) -> Result<(Met, Vec<u8>)> {
        let (applicant, letter) = self.invitation.answer(rng, request)?;
        let r = self.client.replica();
        let contact = Contact { group: r.group(), name: String::new(), list: r.start()?, first: applicant.keys.to_bytes() };
        Ok((Met { digits: applicant.digits, link: Start::Founded(self.client), contact }, letter))
    }
}

/// On the side that reads the code.
pub struct Answering(Joining);

impl Answering {
    pub fn places(&self) -> Places {
        self.0.places()
    }
    pub fn finish(self, reply: &[u8]) -> Result<Met> {
        let (replica, digits) = self.0.finish(reply)?;
        let contact = Contact { group: replica.group(), name: String::new(), list: replica.start()?, first: vec![] };
        Ok(Met { digits, link: Start::Joined(Box::new(replica)), contact })
    }
}

/// What `tend` found.
#[derive(Default, Debug, PartialEq, Eq)]
pub struct Tended {
    /// How many items changed in the vault.
    pub brought: usize,
    /// Changed on both sides.
    pub conflicts: Vec<ItemId>,
    /// This program cannot read what arrived.
    pub unusable: Vec<ItemId>,
    /// Changed here by someone who may only read them. The change stays here, and nothing new arrives until
    /// `follow`.
    pub kept: Vec<ItemId>,
    /// The groups whose link is new, or has something to send. Go on with their `request`.
    pub sending: Vec<Digest>,
}

/// All links of the owner with other people. Like the one with the own devices, they end with a lock.
pub struct Sharing {
    folder: PathBuf,
    contacts: BTreeMap<Digest, Link>,
    items: BTreeMap<Digest, Link>,
    /// Notes that the own group does not have yet. Something else may take their place there first.
    wanted: BTreeMap<ItemId, Wanted>,
}

struct Wanted {
    content: Option<Zeroizing<Vec<u8>>>,
    /// What was there when the owner decided it.
    seen: Vec<VersionId>,
}

fn hex(d: &Digest) -> String {
    d.0.iter().map(|b| format!("{b:02x}")).collect()
}

impl Sharing {
    /// `folder` must belong to this vault only, and be another than that of the own group.
    pub fn new(folder: &Path) -> Self {
        Self { folder: folder.into(), contacts: BTreeMap::new(), items: BTreeMap::new(), wanted: BTreeMap::new() }
    }

    /// Together with `Link::leave`: the notes are gone with the own group.
    pub fn leave(folder: &Path) -> Result<()> {
        match std::fs::remove_dir_all(folder) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(SyncError::Vault(VaultError::Storage)),
            _ => Ok(()),
        }
    }

    /// Opens what the notes and offers speak of, as `tend` does, without changing any of it.
    pub fn load<S: Storage, C: CheckpointStore>(&mut self, own: &Link, vault: &Vault<S, C>, s: &Session) -> Result<()> {
        // Those of the people first: they tell of the items that came from them.
        for _ in 0..2 {
            let Notes { contacts, shared, .. } = self.notes(own)?;
            self.open(own, vault, s, &contacts, &shared)?;
        }
        Ok(())
    }

    /// How many devices this person has. None until they are in.
    pub fn devices(&self, own: &Link, contact: Digest) -> usize {
        self.contacts.get(&contact).and_then(|l| theirs(own, l).ok()).map_or(0, |t| t.len())
    }

    /// Each has its own `request`, and its answer goes to the same one. The server answers `Unknown` or `Shut`
    /// until the other side has let this device in, and again once the item was taken back.
    pub fn links(&mut self) -> impl Iterator<Item = (Digest, &mut Link)> {
        self.contacts.iter_mut().chain(&mut self.items).map(|(d, l)| (*d, l))
    }

    /// Notes that make no sense are passed over: a later version may have written them.
    fn notes(&self, own: &Link) -> Result<Notes> {
        let mut all = BTreeMap::new();
        for (item, versions) in own.replica().items()? {
            // Changed on two devices at once: taking something back wins over giving it, and less over more.
            let read = versions.iter().filter_map(|v| Note::read(v.content.as_ref().filter(|c| is_note(c))?).ok());
            let less = read.reduce(|a, b| match (a, b) {
                (Note::Shared(a), Note::Shared(b)) => Note::Shared(a.or_less(b)),
                (Note::Shared(_), b) => b,
                (a, _) => a,
            });
            if let Some(n) = less {
                all.insert(*item, n);
            }
        }
        for (item, w) in &self.wanted {
            match w.content.as_ref().map(|c| Note::read(c)) {
                Some(Ok(n)) => _ = all.insert(*item, n),
                Some(Err(_)) => {}
                None => _ = all.remove(item),
            }
        }
        let (mut contacts, mut shared, mut foreign) = (BTreeMap::new(), vec![], vec![]);
        for (item, n) in all {
            match n {
                Note::Contact(c) if c.place() == item => _ = contacts.insert(c.group, c),
                Note::Shared(s) if s.place() == item => shared.push(s),
                Note::Foreign(f) if f.place() == item => foreign.push(f),
                _ => {}
            }
        }
        shared.retain(|s| contacts.contains_key(&s.contact));
        foreign.retain(|f| contacts.contains_key(&f.contact));
        Ok(Notes { contacts, shared, foreign })
    }

    pub fn contacts(&self, own: &Link) -> Result<Vec<Contact>> {
        Ok(self.notes(own)?.contacts.into_values().collect())
    }
    pub fn shared(&self, own: &Link) -> Result<Vec<Shared>> {
        Ok(self.notes(own)?.shared.into_iter().filter(|s| s.vault.is_none()).collect())
    }

    fn offers(&self, own: &Link, contacts: &BTreeMap<Digest, Contact>) -> Result<Vec<(Incoming, Digest)>> {
        let mut all: BTreeMap<Digest, (Incoming, Digest)> = BTreeMap::new();
        for contact in contacts.keys() {
            let Some(link) = self.contacts.get(contact).filter(|l| l.replica().joined()) else {
                continue;
            };
            let theirs = |v: &&Version| !own.replica().knew(&v.author);
            let read = link.replica().items()?.filter_map(|(item, versions)| {
                // Without permission wins, if there are several.
                let p = versions.iter().filter(theirs).filter_map(|v| read_note(v.content.as_ref()?).ok()).min_by_key(|p| p.number)?;
                (matches!(p.kind, 3 | 7) && offer_place(&p.group) == *item).then_some((p.group, p.list, p.number == 1, p.kind == 7))
            });
            // The first ones stay, whatever else they may offer.
            let mut read: Vec<_> = read.collect();
            read.sort_by_key(|(g, ..)| (!self.items.contains_key(g), *g));
            let (vaults, items): (Vec<_>, Vec<_>) = read.into_iter().partition(|r| r.3);
            for (group, list, programs, vault) in items.into_iter().take(OFFERS).chain(vaults.into_iter().take(VAULTS)) {
                let known = group == own.replica().group() || contacts.contains_key(&group);
                if !known {
                    let role = self.items.get(&group).filter(|l| l.replica().joined()).and_then(|l| l.replica().role().ok()?);
                    all.entry(group).or_insert((Incoming { group, contact: *contact, item: arrived_as(&group, vault), role, programs, vault }, list));
                }
            }
        }
        Ok(all.into_values().collect())
    }

    pub fn received(&self, own: &Link) -> Result<Vec<Incoming>> {
        Ok(self.all_received(own)?.into_iter().filter(|r| !r.vault).collect())
    }

    /// The vaults of the owner that someone else has too, and then those that came from someone else.
    pub fn vaults(&self, own: &Link) -> Result<(Vec<SharedVault>, Vec<SharedVault>)> {
        let given = self.notes(own)?.shared.into_iter().filter_map(|s| Some(SharedVault { place: s.vault?, group: s.group, contact: s.contact, role: s.role, programs: s.programs }));
        let got = self.all_received(own)?.into_iter().filter(|r| r.vault);
        let got = got.map(|r| SharedVault { place: vaults::arrives_in(&r.group), group: r.group, contact: r.contact, role: r.role, programs: r.programs });
        Ok((given.collect(), got.collect()))
    }

    fn all_received(&self, own: &Link) -> Result<Vec<Incoming>> {
        let Notes { contacts, shared, .. } = self.notes(own)?;
        let ours: BTreeSet<_> = shared.iter().map(|s| s.group).collect();
        Ok(self.offers(own, &contacts)?.into_iter().map(|(r, _)| r).filter(|r| !ours.contains(&r.group)).collect())
    }

    /// Items here that are, or were, someone else's. Also those of which this device knows only from another one.
    /// Those in a vault that was shared say it themselves: see `is_foreign`.
    pub fn foreign(&self, own: &Link) -> Result<BTreeSet<ItemId>> {
        let noted = self.notes(own)?.foreign.into_iter().map(|f| arrived_as(&f.group, f.vault));
        Ok(noted.chain(self.all_received(own)?.into_iter().map(|r| r.item)).collect())
    }

    /// Those that no program may use. Only their owner can allow it. What this device cannot tell, it does not allow.
    /// Not what is in the vaults of others, which says so itself.
    pub fn barred(&self, own: &Link) -> Result<BTreeSet<ItemId>> {
        let noted = self.notes(own)?.foreign.into_iter().filter(|f| !f.vault).map(|f| arrived_as(&f.group, false));
        let mut all: BTreeSet<_> = noted.collect();
        let received = self.received(own)?;
        all.extend(received.iter().map(|r| r.item));
        for r in received.iter().filter(|r| r.programs && r.role.is_some()) {
            all.remove(&r.item);
        }
        Ok(all)
    }

    fn may_manage(own: &Link) -> Result<()> {
        if own.replica().role()? == Some(Role::Manage) { Ok(()) } else { Err(SyncError::NotAllowed) }
    }

    // Meeting someone. Both sides compare the digits, in person or on the phone.

    pub fn greet<S: Storage, C: CheckpointStore>(&self, own: &Link, vault: &Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Greeting> {
        Self::may_manage(own)?;
        let id = vault.identity(s).map_err(SyncError::Vault)?.vault;
        let client = Box::new(Client::found(rng, own.replica().device().again()?, id)?);
        Ok(Greeting { invitation: client.replica().invite_person(rng)?, client })
    }

    pub fn answer(&self, own: &Link, rng: &dyn Entropy, code: &[u8]) -> Result<(Answering, Vec<u8>)> {
        Self::may_manage(own)?;
        let (joining, letter) = Joining::begin_as(rng, own.replica().device(), code)?;
        Ok((Answering(joining), letter))
    }

    /// The owner has compared the digits. Returns the group of the new contact.
    pub fn keep<S: Storage, C: CheckpointStore>(&mut self, own: &Link, vault: &Vault<S, C>, s: &Session, met: Met, name: &str) -> Result<Digest> {
        let contacts = self.notes(own)?.contacts;
        if contacts.len() >= PEOPLE || name.is_empty() || name.len() > NAME {
            return Err(SyncError::Vault(VaultError::ResourceLimit));
        }
        let contact = Contact { name: name.into(), ..met.contact };
        // Someone could show a code for a group that has another meaning here.
        if contact.group == own.replica().group() || contacts.contains_key(&contact.group) || self.items.contains_key(&contact.group) {
            return Err(SyncError::Refused);
        }
        let id = vault.identity(s).map_err(SyncError::Vault)?.vault;
        let client = match met.link {
            Start::Founded(c) => *c,
            Start::Joined(r) => Client::join(*r, id),
        };
        let link = Link::begin(&self.folder.join(hex(&contact.group)), vault, s, Scope::Contact, client)?;
        self.contacts.insert(contact.group, link);
        self.want(own, contact.place(), Some(contact.write()))?;
        Ok(contact.group)
    }

    // What the owner decides. `tend` carries it out.

    /// Also changes the role of someone who has it already. With `programs`, what they allow their programs may
    /// use it as well. That is a request to the program there: whoever can read it could do so anyway.
    #[allow(clippy::too_many_arguments)]
    pub fn share<S: Storage, C: CheckpointStore>(
        &mut self,
        own: &Link,
        vault: &Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        item: ItemId,
        contact: Digest,
        role: Role,
        programs: bool,
    ) -> Result<Digest> {
        Self::may_manage(own)?;
        if role == Role::Manage || !self.notes(own)?.contacts.contains_key(&contact) {
            return Err(SyncError::NotAllowed);
        }
        // What came from someone else is theirs to pass on.
        if self.foreign(own)?.contains(&item) {
            return Err(SyncError::NotAllowed);
        }
        let p = vault.read(s, item).map_err(SyncError::Vault)?.1;
        if is_foreign(&p.shelf.place) || p.kind.is_hidden() {
            return Err(SyncError::NotAllowed);
        }
        self.give(own, vault, s, rng, item, None, contact, role, programs)
    }

    /// The same for a vault with all that is in it, also what comes into it later. It must have a name.
    #[allow(clippy::too_many_arguments)]
    pub fn share_vault<S: Storage, C: CheckpointStore>(
        &mut self,
        own: &Link,
        vault: &Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        place: &str,
        contact: Digest,
        role: Role,
        programs: bool,
    ) -> Result<Digest> {
        Self::may_manage(own)?;
        // The one that everybody has is where everything goes that nobody has thought about.
        if role == Role::Manage || place.is_empty() || is_foreign(place) || !self.notes(own)?.contacts.contains_key(&contact) {
            return Err(SyncError::NotAllowed);
        }
        vault.revision(s, vault_record(place)).map_err(SyncError::Vault)?;
        self.give(own, vault, s, rng, vault_record(place), Some(place), contact, role, programs)
    }

    #[allow(clippy::too_many_arguments)]
    fn give<S: Storage, C: CheckpointStore>(
        &mut self,
        own: &Link,
        vault: &Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        item: ItemId,
        place: Option<&str>,
        contact: Digest,
        role: Role,
        programs: bool,
    ) -> Result<Digest> {
        let shared = self.notes(own)?.shared;
        // Who has left a group never comes back into it, so they get another one, also while others stay in the first.
        let there = |s: &&Shared| {
            let link = (self.contacts.get(&contact), self.items.get(&s.group));
            let (Some(them), Some(link)) = link else {
                return false;
            };
            theirs(own, them).is_ok_and(|t| !t.iter().any(|m| link.replica().knew(&m.0)))
        };
        let here = |s: &&Shared| s.item == item && s.role.is_some();
        let known = shared.iter().filter(here).find(|s| s.contact == contact).or_else(|| shared.iter().filter(here).find(there));
        let before = shared.iter().filter(|s| s.contact == contact && s.item != item && s.vault.is_some() == place.is_some()).count();
        // Every device of everybody is in the group.
        let with: BTreeSet<_> = shared.iter().filter(here).map(|s| s.contact).chain([contact]).collect();
        let devices = own.replica().members()?.count() + with.iter().map(|c| self.devices(own, *c)).sum::<usize>();
        if before >= if place.is_some() { VAULTS } else { OFFERS } || devices > limits::DEVICES {
            return Err(SyncError::Vault(VaultError::ResourceLimit));
        }
        let (group, list) = match known {
            Some(k) => (k.group, k.list),
            None => {
                let id = vault.identity(s).map_err(SyncError::Vault)?.vault;
                let client = Client::found(rng, own.replica().device().again()?, id)?;
                let (group, list) = (client.replica().group(), client.replica().start()?);
                let scope = scope(own, item, place, &group, true);
                self.items.insert(group, Link::begin(&self.folder.join(hex(&group)), vault, s, scope, client)?);
                (group, list)
            }
        };
        let note = Shared { item, group, contact, role: Some(role), programs, vault: place.map(Into::into), list };
        self.want(own, note.place(), Some(note.write()))?;
        Ok(group)
    }

    /// They keep what they have seen. Whoever shares it should change it where it is used.
    pub fn take_back(&mut self, own: &Link, group: Digest, contact: Digest) -> Result<()> {
        Self::may_manage(own)?;
        let mut note = self.notes(own)?.shared.into_iter().find(|s| s.group == group && s.contact == contact).ok_or(SyncError::Refused)?;
        note.role = None;
        note.programs = false;
        self.want(own, note.place(), Some(note.write()))?;
        Ok(())
    }

    /// The other side does not hear of it, and what they shared stays here as an own item. `NotAllowed` while
    /// something is shared with them.
    pub fn forget(&mut self, own: &Link, contact: Digest) -> Result<()> {
        Self::may_manage(own)?;
        let Notes { contacts, shared, foreign } = self.notes(own)?;
        let place = contacts.get(&contact).ok_or(SyncError::Refused)?.place();
        if shared.iter().any(|s| s.contact == contact) {
            return Err(SyncError::NotAllowed);
        }
        self.want(own, place, None)?;
        for f in foreign.iter().filter(|f| f.contact == contact) {
            self.want(own, f.place(), None)?;
        }
        Ok(())
    }

    // Keeping everything as it should be.

    fn want(&mut self, own: &Link, place: ItemId, content: Option<Zeroizing<Vec<u8>>>) -> Result<()> {
        let seen = heads(own, place)?.iter().map(|v| v.id).collect();
        self.wanted.insert(place, Wanted { content, seen });
        Ok(())
    }

    /// If another device was faster, the owner has not seen its note yet: what that one took back stays so.
    fn still_wanted(&mut self, own: &Link, place: ItemId) -> Result<Option<Zeroizing<Vec<u8>>>> {
        let Some(w) = self.wanted.get_mut(&place) else {
            return Ok(None);
        };
        let there = heads(own, place)?;
        for v in there.iter().filter(|v| v.author != own.replica().me() && !w.seen.contains(&v.id)) {
            let read = |c: &Option<Zeroizing<Vec<u8>>>| c.as_ref().and_then(|c| Note::read(c).ok());
            if let (Some(Note::Shared(a)), Some(Note::Shared(b))) = (read(&w.content), read(&v.content)) {
                w.content = Some(a.or_less(b).write());
            }
        }
        w.seen = there.iter().map(|v| v.id).collect();
        Ok(w.content.clone())
    }

    fn wants(own: &Link, item: ItemId, content: Option<&[u8]>) -> Result<bool> {
        let have = heads(own, item)?;
        let same = |v: &Version| v.content.as_ref().map(|c| &c[..]) == content;
        Ok(if have.is_empty() { content.is_some() } else { have.len() > 1 || !same(&have[0]) })
    }

    /// Call it when every link is quiet, after `Link::step` for the own group. Can stop anywhere.
    pub fn tend<S: Storage, C: CheckpointStore>(&mut self, own: &mut Link, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Tended> {
        let mut told = Tended::default();
        if !own.replica().joined() || own.replica().role()?.is_none() {
            return Ok(told);
        }
        // First the notes, so that the other devices of the owner know before anyone else does.
        while let Some(item) = self.wanted.keys().next().copied() {
            let content = self.still_wanted(own, item)?;
            let content = content.as_ref().map(|c| &c[..]);
            if !Self::wants(own, item, content)? {
                self.wanted.remove(&item);
                continue;
            }
            if !own.client.busy() {
                own.put(vault, s, rng, item, content)?;
            }
            told.sending.push(own.replica().group());
            break;
        }
        let Notes { contacts, shared, .. } = self.notes(own)?;
        told.sending.extend(self.open(own, vault, s, &contacts, &shared)?);

        let manages = own.replica().role()? == Some(Role::Manage);
        // The spare is for the own devices only.
        let mine: Vec<_> = members(own)?.into_iter().filter(|m| m.2 != Role::Spare).collect();
        for (group, c) in &contacts {
            let Some(link) = self.contacts.get_mut(group) else {
                continue;
            };
            if manages && link.free() {
                Self::look_after(own, link, vault, s, rng, c, &mine, &shared)?;
            }
            told.sending.extend(link.client.busy().then_some(*group));
        }
        // The own group has to know first, or another device of the owner could get the item without the note.
        if own.replica().role()? >= Some(Role::Write) {
            for (r, _) in self.offers(own, &contacts)?.into_iter().filter(|(r, _)| shared.iter().all(|s| s.group != r.group)) {
                let note = Foreign { group: r.group, contact: r.contact, vault: r.vault };
                if Self::wants(own, note.place(), Some(&note.write()))? {
                    self.want(own, note.place(), Some(note.write()))?;
                    told.sending.push(own.replica().group());
                }
            }
        }
        self.look_after_items(own, vault, s, rng, manages, &mine, &shared, &mut told)?;
        // The owner has deleted it, and the group knows: there is nothing left to share.
        for n in shared.iter().filter(|n| manages && n.role.is_some()) {
            if self.wanted.contains_key(&n.place()) {
                continue;
            }
            let Some(link) = self.items.get(&n.group).filter(|l| l.free()) else {
                continue;
            };
            let there = heads(link, inside(&n.group))?;
            let deleted = !there.is_empty() && there.iter().all(|v| v.content.is_none());
            if deleted && here(vault, s, n.item).map_err(SyncError::Vault)?.0.is_none() {
                self.take_back(own, n.group, n.contact)?;
                told.sending.push(own.replica().group());
            }
        }
        // At last, when they are out, the note about something taken back.
        for n in shared.iter().filter(|n| n.role.is_none()) {
            let gone = |l: &Link| Ok::<_, SyncError>(l.free() && !Self::wants(l, offer_place(&n.group), None)?);
            let out = match (self.contacts.get(&n.contact), self.items.get(&n.group)) {
                (Some(contact), Some(item)) => {
                    let still: BTreeSet<_> = theirs(own, contact).unwrap_or_default().into_iter().map(|m| m.0).collect();
                    item.free() && contact.replica().joined() && gone(contact)? && !members(item)?.iter().any(|m| still.contains(&m.0))
                }
                _ => false,
            };
            if manages && out && !own.client.busy() && !self.wanted.contains_key(&n.place()) {
                own.put(vault, s, rng, n.place(), None)?;
                told.sending.push(own.replica().group());
            }
        }
        Ok(told)
    }

    /// There is a link for each note and each offer, and no other. Returns the new ones.
    fn open<S: Storage, C: CheckpointStore>(&mut self, own: &Link, vault: &Vault<S, C>, s: &Session, contacts: &BTreeMap<Digest, Contact>, shared: &[Shared]) -> Result<Vec<Digest>> {
        let mut new = vec![];
        let id = vault.identity(s).map_err(SyncError::Vault)?.vault;
        let folder = self.folder.clone();
        let open = |group: &Digest, list: &Digest, scope: Scope| {
            let path = folder.join(hex(group));
            match Link::open_as(&path, vault, s, scope.clone(), group)? {
                Opened::Link(l) => Ok(*l),
                _ => Link::begin(&path, vault, s, scope, Client::enter(own.replica().device().again()?, *group, *list, id)),
            }
        };
        self.contacts.retain(|g, _| contacts.contains_key(g));
        for (group, c) in contacts {
            if !self.contacts.contains_key(group) {
                self.contacts.insert(*group, open(group, &c.list, Scope::Contact)?);
                new.push(*group);
            }
        }
        let mut items: BTreeMap<Digest, (Digest, Scope)> = BTreeMap::new();
        for n in shared {
            items.insert(n.group, (n.list, scope(own, n.item, n.vault.as_deref(), &n.group, true)));
        }
        for (r, list) in self.offers(own, contacts)? {
            let place = r.vault.then(|| vaults::arrives_in(&r.group));
            items.entry(r.group).or_insert((list, scope(own, r.item, place.as_deref(), &r.group, false)));
        }
        self.items.retain(|g, _| items.contains_key(g));
        for (group, (list, scope)) in &items {
            if !self.items.contains_key(group) {
                self.items.insert(*group, open(group, list, scope.clone())?);
                new.push(*group);
            }
        }
        for entry in std::fs::read_dir(&self.folder).into_iter().flatten().flatten() {
            let known = |g: &Digest| entry.file_name().to_str() == Some(&hex(g));
            if !contacts.keys().chain(items.keys()).any(known) {
                std::fs::remove_dir_all(entry.path()).map_err(|_| SyncError::Vault(VaultError::Storage))?;
            }
        }
        Ok(new)
    }

    /// The group with one person: the own devices are in it, and what is offered to them.
    #[allow(clippy::too_many_arguments)]
    fn look_after<S: Storage, C: CheckpointStore>(
        own: &Link,
        link: &mut Link,
        vault: &mut Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        contact: &Contact,
        mine: &Members,
        shared: &[Shared],
    ) -> Result<()> {
        let now = members(link)?;
        let mut wanted = [mine.clone(), theirs(own, link)?].concat();
        if !contact.first.is_empty() {
            let keys = PublicKeys::from_bytes(&contact.first)?;
            if !link.replica().knew(&keys.id()) && !own.replica().knew(&keys.id()) {
                wanted.push((keys.id(), keys, Role::Manage));
            }
        }
        if link.set_members(vault, s, rng, &now, wanted)? {
            return Ok(());
        }
        for n in shared.iter().filter(|n| n.contact == contact.group) {
            let offer = n.role.is_some().then(|| write_offer(&n.group, &n.list, n.programs, n.vault.is_some()));
            // Only the one who made it writes it again for those who came since: from anybody else it means nothing.
            let old = offer.is_some() && link.unread(offer_place(&n.group))?;
            if old || Self::wants(link, offer_place(&n.group), offer.as_ref().map(|o| &o[..]))? {
                return link.put(vault, s, rng, offer_place(&n.group), offer.as_ref().map(|o| &o[..]));
            }
        }
        if link.client.tidy(rng, &|_| false)? {
            link.save(vault, s)?;
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn look_after_items<S: Storage, C: CheckpointStore>(
        &mut self,
        own: &Link,
        vault: &mut Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        manages: bool,
        mine: &Members,
        shared: &[Shared],
        told: &mut Tended,
    ) -> Result<()> {
        let foreign = self.foreign(own)?;
        for (group, link) in &mut self.items {
            if let Scope::Vault { apart, .. } = &mut link.scope {
                apart.clone_from(&foreign);
            }
            if !link.free() {
                told.sending.extend(link.client.busy().then_some(*group));
                continue;
            }
            let (item, ours) = match link.scope {
                Scope::Item { here, ours, .. } => (Some(here), ours),
                Scope::Vault { ours, .. } => (None, ours),
                _ => continue,
            };
            if ours && manages {
                let now = members(link)?;
                let mut wanted = mine.clone();
                let mut unsure = false;
                for n in shared.iter().filter(|n| n.group == *group) {
                    let contact = self.contacts.get(&n.contact).filter(|c| c.replica().joined() && !c.replica().conflicting());
                    match (n.role, contact) {
                        (Some(role), Some(c)) => wanted.extend(theirs(own, c)?.into_iter().map(|(id, keys, _)| (id, keys, role))),
                        (Some(_), None) => unsure = true,
                        (None, _) => {}
                    }
                }
                // Not to throw someone out only because their list is not here yet.
                if !unsure && link.set_members(vault, s, rng, &now, wanted)? {
                    told.sending.push(*group);
                    continue;
                }
            }
            // The own group could not take the note yet. Brought now, the item would get there before it.
            if !ours && self.wanted.contains_key(&foreign_place(group)) {
                continue;
            }
            let Some(item) = item else {
                let r = link.step_vault(own, vault, s, rng)?;
                told.brought += r.brought;
                told.sending.extend(r.sending.then_some(*group));
                told.conflicts.extend(r.conflicts);
                told.unusable.extend(r.unusable);
                told.kept.extend(link.differing(vault, s)?);
                continue;
            };
            let r = link.step_item(vault, s, rng)?;
            told.brought += r.brought;
            told.sending.extend(r.sending.then_some(*group));
            if !r.conflicts.is_empty() {
                told.conflicts.push(item);
            }
            if !r.unusable.is_empty() {
                told.unusable.push(item);
            }
            if link.differs(vault, s)? {
                told.kept.push(item);
            }
        }
        Ok(())
    }

    /// The group of an item, and its name there: the one with something to choose, if it was in several.
    fn of<S: Storage, C: CheckpointStore>(&self, vault: &Vault<S, C>, s: &Session, item: ItemId) -> Result<(Digest, ItemId)> {
        let these = self.items.iter().filter_map(|(g, l)| Some((g, l, l.called(vault, s, item)?)));
        these.max_by_key(|(_, l, there)| heads(l, *there).map_or(0, |v| v.len())).map(|(g, _, there)| (*g, there)).ok_or(SyncError::Refused)
    }

    /// Gives up what was changed here, for what the group has. For someone who may only read.
    pub fn follow<S: Storage, C: CheckpointStore>(&self, vault: &mut Vault<S, C>, s: &Session, item: ItemId) -> Result<()> {
        let (group, there) = self.of(vault, s, item)?;
        let link = self.items.get(&group).ok_or(SyncError::Refused)?;
        if !matches!(link.scope, Scope::Item { ours: false, .. } | Scope::Vault { ours: false, .. }) {
            return Err(SyncError::NotAllowed);
        }
        let [version] = &heads(link, there)?[..] else {
            return Err(SyncError::Conflicting);
        };
        let (base, rules, shelf) = here(vault, s, item).map_err(SyncError::Vault)?;
        let mut payload = version.content.as_ref().map(|c| incoming_shared(c)).transpose().map_err(SyncError::Vault)?;
        if let Some(p) = &mut payload {
            (p.rules, p.shelf) = (rules, shelf);
        }
        if base.is_some() || payload.is_some() {
            vault.bring(s, &[(item, base, payload)]).map_err(SyncError::Vault)?;
        }
        Ok(())
    }

    /// What the owner can choose from when both sides have changed an item. See `Link::choices`.
    pub fn choices<S: Storage, C: CheckpointStore>(&self, vault: &Vault<S, C>, s: &Session, item: ItemId) -> Result<Vec<Choice>> {
        let (group, there) = self.of(vault, s, item)?;
        self.items.get(&group).ok_or(SyncError::Refused)?.choices(there)
    }

    /// See `Link::choose`.
    #[allow(clippy::too_many_arguments)]
    pub fn choose<S: Storage, C: CheckpointStore>(
        &mut self,
        vault: &mut Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        item: ItemId,
        seen: &[VersionId],
        wanted: Option<VersionId>,
    ) -> Result<()> {
        let (group, there) = self.of(vault, s, item)?;
        self.items.get_mut(&group).ok_or(SyncError::Refused)?.choose(vault, s, rng, there, seen, wanted)
    }
}

/// Whether someone came since this was written, and cannot read it yet.
pub(crate) fn unread(client: &Client, item: ItemId) -> Result<bool> {
    let newest = client.replica().members()?.map(|(_, m)| m.since).max();
    Ok(client.replica().items()?.any(|(i, v)| *i == item && v.iter().any(|v| Some(v.list) < newest)))
}

impl Link {
    fn unread(&self, item: ItemId) -> Result<bool> {
        unread(&self.client, item)
    }

    /// Whether the group can be changed now.
    pub(crate) fn free(&self) -> bool {
        !self.broken && !self.client.busy() && self.replica().joined() && !self.replica().conflicting()
    }

    /// Whether a reader has changed what they got.
    fn differs<S: Storage, C: CheckpointStore>(&self, vault: &Vault<S, C>, s: &Session) -> Result<bool> {
        let Scope::Item { there, ours: false, .. } = self.scope else {
            return Ok(false);
        };
        if self.replica().role()? != Some(Role::Read) {
            return Ok(false);
        }
        match View::new(&self.scope, vault, s)?.read(there) {
            Ok(mine) => Ok(!heads(self, there)?.iter().any(|v| v.content.as_ref().is_some_and(|c| **c == *mine))),
            Err(VaultError::NotFound) => Ok(false),
            Err(e) => Err(SyncError::Vault(e)),
        }
    }

    /// Writes something that is not an item, over all that is there.
    fn put<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy, item: ItemId, content: Option<&[u8]>) -> Result<()> {
        let replaces = heads(self, item)?.iter().map(|v| v.id).take(limits::REPLACES).collect();
        self.saving(vault, s, |client, _| client.choose(rng, Edit { item, replaces, content }))
    }

    /// Returns whether anything had to be changed. Those who come do not see what was before.
    fn set_members<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy, now: &Members, mut wanted: Members) -> Result<bool> {
        // Whoever was removed cannot come back, also if this device has not heard yet why.
        wanted.retain(|(id, ..)| now.iter().any(|m| m.0 == *id) || !self.replica().knew(id));
        wanted.sort_by_key(|m| m.0);
        wanted.dedup_by_key(|m| m.0);
        let same = now.len() == wanted.len() && now.iter().zip(&wanted).all(|(a, b)| (a.0, a.2) == (b.0, b.2));
        if same || self.replica().role()? != Some(Role::Manage) {
            return Ok(false);
        }
        let list = wanted.into_iter().map(|(_, keys, role)| (keys, role)).collect();
        self.change(vault, s, rng, list, History::FromNow)?;
        Ok(true)
    }

    /// As `step`, for the one item of this group.
    fn step_item<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Report> {
        let scope = self.scope.clone();
        let Scope::Item { here: item, there, ours } = scope else {
            return Err(SyncError::NotAllowed);
        };
        let Some(role) = self.replica().role()? else {
            return Ok(Report::default());
        };
        self.saving(vault, s, |client, vault| {
            let mut plan = client.look(&View::new(&scope, vault, s)?)?;
            let mut report = Report::default();
            // Nothing else belongs here, whatever they send.
            for (_, content) in std::mem::take(&mut plan.bring).into_iter().filter(|(i, _)| *i == there) {
                match content.map(|c| incoming_shared(&c)).transpose() {
                    // Nobody else deletes an item of its owner.
                    Ok(None) if ours => {}
                    Ok(payload) => {
                        let (base, rules, shelf) = here(vault, s, item).map_err(SyncError::Vault)?;
                        let payload = payload.map(|mut p| {
                            (p.rules, p.shelf) = (rules, shelf);
                            p
                        });
                        vault.bring(s, &[(item, base, payload)]).map_err(SyncError::Vault)?;
                        report.brought += 1;
                    }
                    Err(_) => report.unusable.push(item),
                }
            }
            if report.brought > 0 {
                plan = client.look(&View::new(&scope, vault, s)?)?;
            }
            if plan.conflicts.contains(&there) {
                report.conflicts.push(item);
            }
            // Who only reads keeps their change to themselves, and who deletes what they got only lets go of it.
            let mine = ours || here(vault, s, item).map_err(SyncError::Vault)?.0.is_some();
            plan.send.retain(|i| *i == there && mine && role >= Role::Write);
            // Who wrote a version is shown to both, so nothing is written again only to save room.
            report.sending = client.full() && client.tidy(rng, &|_| false)? || client.send(rng, &View::new(&scope, vault, s)?, &plan)?;
            if ours && unread(client, there)? && !report.sending && role >= Role::Write {
                client.reissue(rng, &[there])?;
                report.sending = true;
            }
            report.sending = report.sending || client.tidy(rng, &|_| false)?;
            Ok(report)
        })
    }
}
