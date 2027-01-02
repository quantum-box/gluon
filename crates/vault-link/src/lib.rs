//! Ties an open vault to its group of devices (docs/adr/0008-sync.md): what the others changed goes into the
//! vault, what changed here goes out, and everything needed to go on is kept in a folder beside the vault.
//!
//! The network is left to the caller: send `request` to the server, and hand its answer to `answered`. After
//! `Outcome::Quiet` call `step`; if that leaves something to send, go on with `request`.
//!
//! Drop the link when the vault is locked. It holds the keys of this device and the contents of the items.
//!
//! **Trial.** Only for what can be replaced, as `vault-sync` is.

mod files;
mod share;
mod spare;
mod vaults;

pub use share::{Answering, Contact, Greeting, Incoming, Met, Shared, SharedVault, Sharing, Tended};
pub use spare::{Entering, SpareState, Spares, Web};
pub use vaults::{is_foreign, vault_name, vault_record};

use files::Files;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use vault_crypto::{Entropy, intent_digest};
use vault_format::{ItemPayload, Rule, Sealed, Shelf, cbor::*};
use vault_platform::CheckpointStore;
use vault_protocol::{Session, Vault};
use vault_store::Storage;
use vault_sync::*;
use vault_types::{ItemId, RevisionId, VaultError, VaultId, VaultIdentity, format};
use zeroize::Zeroizing;

/// In one step of the vault. Each step writes the whole list of items again, so not one by one.
const AT_ONCE: usize = 500;

/// The contents go through the server with the number that says how to read them. The rules for programs stay
/// out: what a program may do without asking is allowed on the device where it happens, and nowhere else.
fn outgoing(mut p: ItemPayload) -> Result<Zeroizing<Vec<u8>>, VaultError> {
    p.rules.clear();
    let plain = p.encode()?;
    let mut w = Writer::with_capacity(plain.len() + 32);
    w.array(2).u64(p.schema()).bytes(&plain);
    Ok(w.finish())
}

/// Written in the one way that `outgoing` would, or it would look changed as soon as it is in the vault.
fn incoming(content: &[u8]) -> Result<ItemPayload, VaultError> {
    let mut r = Reader::new(content, limits::CHANGES)?;
    if r.array(2)? != 2 {
        return Err(VaultError::IntegrityFailure);
    }
    let (schema, plain) = (r.u64()?, r.bytes(vault_types::limits::ITEM_PLAIN)?);
    r.end()?;
    if schema > format::SCHEMA {
        return Err(VaultError::UnsupportedFormat);
    }
    let p = ItemPayload::decode(schema, plain)?;
    if !p.rules.is_empty() || p.schema() != schema || **p.encode()? != *plain {
        return Err(VaultError::IntegrityFailure);
    }
    Ok(p)
}

/// As `incoming`, from another person. What is hidden from the owner is never theirs to send.
fn incoming_shared(content: &[u8]) -> Result<ItemPayload, VaultError> {
    incoming(content).and_then(|p| if p.kind.is_hidden() { Err(VaultError::IntegrityFailure) } else { Ok(p) })
}

/// Which group a link belongs to, and so what of the vault goes there. A file of one never opens as another's:
/// otherwise whoever can swap two folders could have the whole vault sent to someone it is shared with.
#[derive(Clone, PartialEq, Eq, Debug)]
enum Scope {
    /// The devices of the owner. Everything.
    Own,
    /// Those of the owner and of one other person. Nothing: they only tell each other what is shared.
    Contact,
    /// One item, which has another name in the group than in the vault.
    Item { here: ItemId, there: ItemId, ours: bool },
    /// Every item that `Shelf::place` says is in this vault.
    /// `apart` are those that came from someone else one by one: they are not passed on.
    Vault { place: String, group: vault_types::Digest, own: vault_types::Digest, ours: bool, apart: BTreeSet<ItemId> },
}

struct View<'a, S: Storage, C: CheckpointStore> {
    scope: &'a Scope,
    /// For a vault.
    inside: Option<vaults::Inside>,
    vault: &'a Vault<S, C>,
    session: &'a Session,
    id: VaultId,
    sequence: u64,
}

impl<'a, S: Storage, C: CheckpointStore> View<'a, S, C> {
    fn new(scope: &'a Scope, vault: &'a Vault<S, C>, session: &'a Session) -> Result<Self> {
        let (id, sequence) = (vault.identity(session).map_err(SyncError::Vault)?.vault, vault.sequence(session).map_err(SyncError::Vault)?);
        let inside = match scope {
            Scope::Vault { place, group, own, apart, .. } => Some(vaults::Inside::of((place, group, own, apart), vault, session).map_err(SyncError::Vault)?),
            _ => None,
        };
        Ok(Self { scope, inside, vault, session, id, sequence })
    }

    /// The item here that has this name in the group of a vault.
    fn here(&self, there: ItemId) -> Option<ItemId> {
        self.inside.as_ref()?.here(there)
    }
}

impl<S: Storage, C: CheckpointStore> Local for View<'_, S, C> {
    fn vault(&self) -> VaultId {
        self.id
    }
    fn sequence(&self) -> u64 {
        self.sequence
    }
    fn items(&self) -> Result<Vec<ItemId>, VaultError> {
        if let Some(inside) = &self.inside {
            return Ok(inside.items());
        }
        let all = self.vault.items(self.session)?;
        Ok(match *self.scope {
            Scope::Own => all,
            Scope::Contact | Scope::Vault { .. } => vec![],
            // What its owner put in the trash is gone for everybody else, and comes back with it.
            Scope::Item { here, there, ours } => {
                let there_still = all.contains(&here) && !(ours && self.vault.read(self.session, here).is_ok_and(|(_, p)| p.shelf.trashed.is_some()));
                if there_still { vec![there] } else { vec![] }
            }
        })
    }
    fn read(&self, item: ItemId) -> Result<Zeroizing<Vec<u8>>, VaultError> {
        if let Some(name) = self.inside.as_ref().and_then(|i| i.name(item)) {
            return outgoing(name);
        }
        let item = match self.scope {
            Scope::Vault { .. } => self.here(item).ok_or(VaultError::NotFound)?,
            Scope::Item { here, there, .. } if item == *there => *here,
            Scope::Own => item,
            _ => return Err(VaultError::NotFound),
        };
        let mut p = self.vault.read(self.session, item)?.1;
        if *self.scope != Scope::Own {
            // How the owner keeps it, and what it was before, is nobody else's.
            p.shelf = Shelf::default();
        }
        outgoing(p)
    }
}

pub enum Opened {
    Link(Box<Link>),
    /// This vault does not sync.
    None,
    /// The keys of the vault were replaced. Those of this device were kept with the old ones, so whoever has
    /// the old ones may have them too. Remove this device on another one, and add it again as a new one.
    Outdated,
}

#[derive(Default, Debug, PartialEq, Eq)]
pub struct Report {
    /// How many items changed in the vault.
    pub brought: usize,
    /// Changed on several devices. The vault keeps its own version until the owner chooses.
    pub conflicts: Vec<ItemId>,
    /// Damaged in this vault. They stay as they are.
    pub unreadable: Vec<ItemId>,
    /// Another device sent what this program cannot read: it is too old, or the other one is broken.
    pub unusable: Vec<ItemId>,
    /// `request` has something to send.
    pub sending: bool,
}

/// For `Client::tidy`, among the own devices. Of the notes about sharing it matters which device wrote them.
fn may_move(content: Option<&[u8]>) -> bool {
    !content.is_some_and(share::is_note)
}

/// One of the versions of an item, for the owner to look at.
pub struct Choice {
    pub id: VersionId,
    /// The device that wrote it.
    pub author: vault_types::Digest,
    /// `None`: deleted there. An error if this program cannot read it.
    pub content: Result<Option<ItemPayload>, VaultError>,
}

pub struct Link {
    scope: Scope,
    client: Client,
    files: Files,
    /// Something could not be saved, so what is here may be ahead of the disk. Only opening again helps.
    broken: bool,
}

fn context(id: &VaultIdentity, scope: &Scope, group: &vault_types::Digest) -> Vec<u8> {
    let mut w = Writer::default();
    let kind = match scope {
        Scope::Own => None,
        Scope::Contact => Some(1),
        Scope::Item { .. } => Some(2),
        Scope::Vault { .. } => Some(3),
    };
    if let Some(kind) = kind {
        w.array(6).text("gluon-share-record").u64(FORMAT).bytes(&id.owner.0).bytes(&id.vault.0).u64(kind).bytes(&group.0);
        return w.finish_public();
    }
    w.array(4).text("gluon-sync-record").u64(FORMAT).bytes(&id.owner.0).bytes(&id.vault.0);
    w.finish_public()
}

impl Link {
    /// Starts a group with this device alone. `folder` must belong to this vault only.
    pub fn found<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Self> {
        let id = vault.identity(s).map_err(SyncError::Vault)?;
        Self::begin(folder, vault, s, Scope::Own, Client::found(rng, Device::generate(rng)?, id.vault)?)
    }

    /// With the replica that `Joining` ended with. The owner must have compared the digits.
    pub fn join<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session, replica: Replica) -> Result<Self> {
        let id = vault.identity(s).map_err(SyncError::Vault)?;
        Self::begin(folder, vault, s, Scope::Own, Client::join(replica, id.vault))
    }

    fn begin<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session, scope: Scope, client: Client) -> Result<Self> {
        if scope == Scope::Own && matches!(Self::open(folder, vault, s)?, Opened::Link(_)) {
            return Err(SyncError::Vault(VaultError::AlreadyExists));
        }
        vault_store::create_folder(folder).map_err(SyncError::Vault)?;
        let files = Files::new(folder);
        files.remove().map_err(SyncError::Vault)?;
        let mut link = Self { scope, client, files, broken: false };
        link.save(vault, s)?;
        Ok(link)
    }

    pub fn open<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session) -> Result<Opened> {
        // It names its own group, and there is no other to compare it with.
        Self::open_as(folder, vault, s, Scope::Own, &vault_types::Digest([0; 32]))
    }

    fn open_as<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session, scope: Scope, group: &vault_types::Digest) -> Result<Opened> {
        let id = vault.identity(s).map_err(SyncError::Vault)?;
        let mut files = Files::new(folder);
        let Some(bytes) = files.read_record().map_err(SyncError::Vault)? else {
            return Ok(Opened::None);
        };
        let read = || {
            let mut r = Reader::new(&bytes, usize::MAX)?;
            let fields = r.map_len(usize::MAX)?;
            if r.f(0)?.u64()? != FORMAT {
                return Err(VaultError::UnsupportedFormat);
            }
            let vault: [u8; 16] = r.f(1)?.fixed()?;
            let sealed = Sealed { nonce: r.f(2)?.fixed()?, commitment: r.f(3)?.fixed()?, ciphertext: r.f(4)?.bytes(usize::MAX)?.to_vec() };
            // Not sealed, but a wrong one leads to messages that do not fit the record.
            let base = if fields == 6 { r.f(5)?.u64()? } else { 0 };
            r.end()?;
            if fields == 5 || base > 0 { Ok((VaultId(vault), sealed, base)) } else { Err(VaultError::IntegrityFailure) }
        };
        let (of, sealed, base) = read().map_err(SyncError::Vault)?;
        if of != id.vault {
            return Ok(Opened::Outdated);
        }
        let record = vault.open_beside(s, &context(&id, &scope, group), &sealed).map_err(SyncError::Vault)?;
        let client = {
            // `resume` asks for them in order.
            let next = files.reader(base).map_err(SyncError::Vault)?;
            Client::resume(&record, next)?
        };
        if client.base() != base {
            return Err(SyncError::Refused);
        }
        // From a moment before a crash. They do no harm, so it may fail.
        _ = files.remove_others();
        Ok(Opened::Link(Box::new(Self { scope, client, files, broken: false })))
    }

    /// Stops syncing here. The others and the server do not hear of it: remove this device there too.
    pub fn leave(folder: &Path) -> Result<()> {
        Files::new(folder).remove().map_err(SyncError::Vault)
    }

    fn save<S: Storage, C: CheckpointStore>(&mut self, vault: &Vault<S, C>, s: &Session) -> Result<()> {
        self.write(vault, s)?;
        self.shrink(vault, s)
    }

    /// The same messages go that the server lets go of. What is on the disk is right before and after.
    fn shrink<S: Storage, C: CheckpointStore>(&mut self, vault: &Vault<S, C>, s: &Session) -> Result<()> {
        if !self.client.untidy() {
            return Ok(());
        }
        let stored = Files::read_again(&self.files).map_err(SyncError::Vault)?;
        self.client.shrink(stored)?;
        self.write(vault, s)
    }

    fn write<S: Storage, C: CheckpointStore>(&mut self, vault: &Vault<S, C>, s: &Session) -> Result<()> {
        self.broken = true;
        let mut write = || {
            let whole = self.client.whole();
            if let Some(all) = &whole {
                self.files.restart(self.client.base(), all)?;
            }
            let base = self.client.base();
            let id = vault.identity(s)?;
            let record = self.client.record().map_err(|_| VaultError::IntegrityFailure)?;
            let sealed = vault.seal_beside(s, &context(&id, &self.scope, &self.client.replica().group()), &record)?;
            let mut w = Writer::default();
            w.map(5 + u64::from(base > 0)).f(0).u64(FORMAT).f(1).bytes(&id.vault.0);
            w.f(2).bytes(&sealed.nonce).f(3).bytes(&sealed.commitment).f(4).bytes(&sealed.ciphertext);
            if base > 0 {
                w.f(5).u64(base);
            }
            self.files.save(&self.client.fresh(), &w.finish_public())?;
            if whole.is_some() { self.files.remove_others() } else { Ok(()) }
        };
        write().map_err(SyncError::Vault)?;
        self.broken = false;
        Ok(())
    }

    /// Whatever `change` did is saved, also if it ended with an error: it may have come some of the way.
    fn saving<S: Storage, C: CheckpointStore, T>(
        &mut self,
        vault: &mut Vault<S, C>,
        s: &Session,
        change: impl FnOnce(&mut Client, &mut Vault<S, C>) -> Result<T>,
    ) -> Result<T> {
        if self.broken {
            return Err(SyncError::Vault(VaultError::Storage));
        }
        let done = change(&mut self.client, vault);
        self.save(vault, s)?;
        done
    }

    /// See `Client::catching_up`.
    pub fn catching_up(&self) -> bool {
        self.client.catching_up()
    }

    /// How much of its room this group uses, if the server has said.
    pub fn room(&self) -> Option<Room> {
        self.client.room()
    }

    /// The server had no room for the last message.
    pub fn full(&self) -> bool {
        self.client.full()
    }

    /// The devices, the invitations, and whether something contradicts itself.
    pub fn replica(&self) -> &Replica {
        self.client.replica()
    }

    pub fn request(&self) -> Result<Request> {
        if self.broken { Err(SyncError::Vault(VaultError::Storage)) } else { self.client.request() }
    }

    /// See `Client::answered`.
    pub fn answered<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session, request: &Request, status: u16, body: &[u8]) -> Result<Outcome> {
        self.saving(vault, s, |client, _| client.answered(request, status, body))
    }

    /// Compares the vault with what the devices have, brings in what is new, and prepares what to send. Can
    /// stop anywhere: the next time finds what is left.
    pub fn step<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Report> {
        self.saving(vault, s, |client, vault| {
            let mut plan = client.look(&View::new(&Scope::Own, vault, s)?)?;
            let mut report = Report::default();
            let mut twins = twins(client, vault, s, &plan)?;
            let mut changes = Vec::new();
            for (item, content) in std::mem::take(&mut plan.bring) {
                if content.as_ref().is_some_and(|c| share::is_note(c)) {
                    continue; // about sharing, and not for the vault
                }
                // Only for one that is new here: one that is here already simply changes.
                let new = here(vault, s, item).map_err(SyncError::Vault)?.0.is_none();
                let twin = content.as_ref().filter(|_| new).and_then(|c| twins.get_mut(&intent_digest(c))?.pop());
                let payload = match content.map(|c| incoming(&c)).transpose() {
                    Ok(p) => p,
                    Err(_) => {
                        report.unusable.push(item);
                        continue;
                    }
                };
                changes.push((item, twin, payload));
            }
            for some in changes.chunks_mut(AT_ONCE) {
                report.brought += some.len();
                let mut all = Vec::with_capacity(some.len());
                for (item, twin, payload) in some {
                    let (base, rules, _) = here(vault, s, twin.unwrap_or(*item)).map_err(SyncError::Vault)?;
                    if let Some(twin) = twin {
                        all.push((*twin, base, None));
                    }
                    let payload = payload.take().map(|mut p| {
                        p.rules = rules;
                        p
                    });
                    all.push((*item, base.filter(|_| twin.is_none()), payload));
                }
                vault.bring(s, &all).map_err(SyncError::Vault)?;
            }
            if report.brought > 0 {
                plan = client.look(&View::new(&Scope::Own, vault, s)?)?;
            }
            let view = View::new(&Scope::Own, vault, s)?;
            report.sending = client.full() && client.tidy(rng, &may_move)? || client.send(rng, &view, &plan)? || client.tidy(rng, &may_move)?;
            let notes: BTreeSet<_> = client.replica().items()?.filter(|(_, v)| v.iter().any(|v| v.content.as_ref().is_some_and(|c| share::is_note(c)))).map(|(i, _)| *i).collect();
            plan.conflicts.retain(|i| !notes.contains(i));
            (report.conflicts, report.unreadable) = (plan.conflicts, plan.unreadable);
            Ok(report)
        })
    }

    /// What the owner can choose from when an item was changed on several devices.
    pub fn choices(&self, item: ItemId) -> Result<Vec<Choice>> {
        let versions = self.replica().items()?.find(|(i, _)| **i == item).map_or(&[][..], |(_, v)| v);
        let choice = |v: &Version| Choice { id: v.id, author: v.author, content: v.content.as_ref().map(|c| incoming(c)).transpose() };
        Ok(versions.iter().map(choice).collect())
    }

    /// The owner wants this version, and has seen the others in `seen`. With `None` it is the one in the vault.
    /// The vault follows with the next `step` after it was sent. `NotAllowed` while something else is on its way.
    pub fn choose<S: Storage, C: CheckpointStore>(
        &mut self,
        vault: &mut Vault<S, C>,
        s: &Session,
        rng: &dyn Entropy,
        item: ItemId,
        seen: &[VersionId],
        wanted: Option<VersionId>,
    ) -> Result<()> {
        let scope = self.scope.clone();
        self.saving(vault, s, |client, vault| {
            let content = match wanted {
                Some(id) => {
                    let versions = client.replica().items()?.find(|(i, _)| **i == item).map_or(&[][..], |(_, v)| v);
                    let version = versions.iter().find(|v| v.id == id).ok_or(SyncError::Refused)?;
                    // Never settle for something that the owner could not have looked at.
                    version.content.as_ref().map(|c| incoming(c).map(|_| c.clone())).transpose().map_err(SyncError::Vault)?
                }
                None => match View::new(&scope, vault, s)?.read(item) {
                    Ok(c) => Some(c),
                    Err(VaultError::NotFound) => None,
                    Err(e) => return Err(SyncError::Vault(e)),
                },
            };
            client.choose(rng, Edit { item, replaces: seen.to_vec(), content: content.as_ref().map(|c| &c[..]) })
        })
    }

    /// Adds, removes or changes devices: this is the whole new list. See `Client::change`.
    pub fn change<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy, members: Vec<(PublicKeys, Role)>, history: History) -> Result<()> {
        self.saving(vault, s, |client, _| client.change(rng, members, history))
    }

    /// See `Client::settle`.
    pub fn settle<S: Storage, C: CheckpointStore>(&mut self, vault: &mut Vault<S, C>, s: &Session) -> Result<()> {
        self.saving(vault, s, |client, _| {
            client.settle();
            Ok(())
        })
    }
}

/// The revision in the vault, and what stays with the item here: the rules that the owner has allowed on this
/// device, and towards other people also how it is kept.
fn here<S: Storage, C: CheckpointStore>(vault: &Vault<S, C>, s: &Session, item: ItemId) -> Result<(Option<RevisionId>, Vec<Rule>, Shelf), VaultError> {
    match vault.read(s, item) {
        Ok((base, mut old)) => Ok((Some(base), std::mem::take(&mut old.rules), std::mem::take(&mut old.shelf))),
        Err(VaultError::NotFound) => Ok((None, vec![], Shelf::default())),
        Err(e) => Err(e),
    }
}

/// Items that no other device has ever seen, by their contents. A vault from a backup has new names for all of
/// its items, so everything would be there twice after it joins its old group. One that says exactly the same
/// as an item that arrives gives way to it.
fn twins<S: Storage, C: CheckpointStore>(client: &Client, vault: &Vault<S, C>, s: &Session, plan: &Plan) -> Result<BTreeMap<[u8; 32], Vec<ItemId>>> {
    let mut twins = BTreeMap::<_, Vec<_>>::new();
    if plan.bring.is_empty() {
        return Ok(twins);
    }
    let there: BTreeSet<_> = client.replica().items()?.map(|(i, _)| *i).collect();
    let view = View::new(&Scope::Own, vault, s)?;
    for item in plan.send.iter().filter(|i| !there.contains(i)) {
        match view.read(*item) {
            Ok(content) => twins.entry(intent_digest(&content)).or_default().push(*item),
            Err(VaultError::NotFound) => {} // deleted here
            Err(e) => return Err(SyncError::Vault(e)),
        }
    }
    Ok(twins)
}
