//! Starting on a new device with the Secret Key and the master password (docs/adr/0012-start-anywhere.md):
//! what a managing device does so that it works, and what the new one does. The network is the caller's.

use super::*;
use std::fs;
use vault_crypto::SecretKey;
use vault_types::Digest;

/// To the sync server: `pass` is the bearer token.
pub struct Web {
    pub method: &'static str,
    pub path: String,
    pub pass: Zeroizing<String>,
    pub header: Option<(&'static str, String)>,
    pub body: Vec<u8>,
}

impl From<SpareRequest> for Web {
    fn from(r: SpareRequest) -> Self {
        let (method, header, body) = match r.what {
            SpareWhat::Get => ("GET", None, vec![]),
            SpareWhat::Put { fetch, body } => ("PUT", Some(("x-fetch", fetch)), body),
            SpareWhat::Delete => ("DELETE", None, vec![]),
        };
        Self { method, path: format!("/v1/box/{}", r.place), pass: r.pass, header, body }
    }
}

impl From<Request> for Web {
    fn from(r: Request) -> Self {
        let path = format!("/v1/{}?at={}{}", r.group, r.at, r.more);
        match r.send {
            None => Self { method: "GET", path, pass: r.pass, header: None, body: vec![] },
            Some(p) => Self { method: "POST", path, pass: r.pass, header: p.access.map(|a| ("x-access", a)), body: p.body },
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SpareState {
    None,
    /// The box is not on the server yet, so the Secret Key opens nothing.
    Waiting,
    Ready,
    /// Another device made it, and only that one can show it. Any that manages can make a new one.
    Elsewhere,
}

enum Asked {
    Put(Digest),
    Delete,
}

/// Kept beside the link, on devices that manage the others.
pub struct Spares {
    path: PathBuf,
    now: Option<Spare>,
    /// The list that the box on the server names.
    written: Option<Digest>,
    /// Their boxes have to go.
    old: Vec<Spare>,
    asked: Option<Asked>,
}

fn beside(id: &VaultIdentity) -> Vec<u8> {
    let mut w = Writer::default();
    w.array(4).text("gluon-spare-record").u64(FORMAT).bytes(&id.owner.0).bytes(&id.vault.0);
    w.finish_public()
}

fn members(link: &Link) -> Result<Vec<(PublicKeys, Role)>> {
    Ok(link.replica().members()?.map(|(_, m)| (m.keys.clone(), m.role)).collect())
}

impl Spares {
    fn path(folder: &Path) -> PathBuf {
        folder.join("spare")
    }

    /// `folder` is that of the link.
    pub fn open<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session) -> Result<Self> {
        let path = Self::path(folder);
        let none = |path| Self { path, now: None, written: None, old: vec![], asked: None };
        let bytes = match fs::read(&path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(none(path)),
            Err(_) => return Err(SyncError::Vault(VaultError::Storage)),
        };
        let id = vault.identity(s).map_err(SyncError::Vault)?;
        let read = || {
            let mut r = Reader::new(&bytes, usize::MAX)?;
            let fields = r.map_len(usize::MAX)?;
            if r.f(0)?.u64()? != FORMAT {
                return Err(VaultError::UnsupportedFormat);
            }
            let sealed = Sealed { nonce: r.f(1)?.fixed()?, commitment: r.f(2)?.fixed()?, ciphertext: r.f(3)?.bytes(usize::MAX)?.to_vec() };
            r.end()?;
            if fields != 4 {
                return Err(VaultError::IntegrityFailure);
            }
            let plain = vault.open_beside(s, &beside(&id), &sealed)?;
            let mut r = Reader::new(&plain, usize::MAX)?;
            r.array(3)?;
            let now = if r.array(1)? == 1 { Some(r.bytes(usize::MAX)?.to_vec()) } else { None };
            let written = if r.array(1)? == 1 { Some(Digest(r.fixed()?)) } else { None };
            let old = (0..r.array(usize::MAX)?).map(|_| Ok(r.bytes(usize::MAX)?.to_vec())).collect::<Result<Vec<_>, VaultError>>()?;
            r.end()?;
            Ok((now.map(Zeroizing::new), written, old.into_iter().map(Zeroizing::new).collect::<Vec<_>>()))
        };
        let (now, written, old) = read().map_err(SyncError::Vault)?;
        let old = old.iter().map(|o| Spare::decode(o)).collect::<Result<_>>()?;
        Ok(Self { path, now: now.map(|n| Spare::decode(&n)).transpose()?, written, old, asked: None })
    }

    fn save<S: Storage, C: CheckpointStore>(&self, vault: &Vault<S, C>, s: &Session) -> Result<()> {
        let mut w = Writer::default();
        w.array(3).array(self.now.iter().len());
        if let Some(n) = &self.now {
            w.bytes(&n.encode());
        }
        w.array(self.written.iter().len());
        if let Some(d) = &self.written {
            w.bytes(&d.0);
        }
        w.array(self.old.len());
        for o in &self.old {
            w.bytes(&o.encode());
        }
        let write = || {
            let sealed = vault.seal_beside(s, &beside(&vault.identity(s)?), &w.finish())?;
            let mut w = Writer::default();
            w.map(4).f(0).u64(FORMAT).f(1).bytes(&sealed.nonce).f(2).bytes(&sealed.commitment).f(3).bytes(&sealed.ciphertext);
            files::replace(&self.path, &w.finish_public())
        };
        write().map_err(SyncError::Vault)
    }

    /// Takes the place of an earlier one. Slow. The password must be that of this vault. Nothing works before
    /// `state` says `Ready`: go on with `tend`.
    pub fn make<S: Storage, C: CheckpointStore>(&mut self, link: &Link, vault: &Vault<S, C>, s: &Session, rng: &dyn Entropy, secret: SecretKey, password: &[u8]) -> Result<()> {
        if link.replica().role()? != Some(Role::Manage) {
            return Err(SyncError::NotAllowed);
        }
        self.old.extend(self.now.replace(Spare::make(rng, secret, password)?));
        (self.written, self.asked) = (None, None);
        self.save(vault, s)
    }

    pub fn state(&self, link: &Link) -> Result<SpareState> {
        if !link.replica().joined() {
            return Ok(SpareState::None);
        }
        let there = |id: &Digest| link.replica().members().map(|mut all| all.any(|(i, m)| i == id && m.role == Role::Spare));
        if let Some(id) = self.now.as_ref().map(|n| n.public().id()) {
            if there(&id)? {
                return Ok(if self.written.is_some() { SpareState::Ready } else { SpareState::Waiting });
            }
            if !link.replica().knew(&id) {
                return Ok(SpareState::Waiting);
            }
        }
        let other = link.replica().members()?.any(|(_, m)| m.role == Role::Spare);
        Ok(if other { SpareState::Elsewhere } else { SpareState::None })
    }

    /// For the owner to look at again. Only one that works.
    pub fn secret(&self, link: &Link) -> Result<Option<&SecretKey>> {
        Ok(self.now.as_ref().filter(|_| self.state(link) == Ok(SpareState::Ready)).map(Spare::secret))
    }

    /// The next thing to do, once the link has nothing on its way: either the link has something to send now,
    /// or this returns what to ask, or nothing is left.
    pub fn tend<S: Storage, C: CheckpointStore>(&mut self, link: &mut Link, vault: &mut Vault<S, C>, s: &Session, rng: &dyn Entropy) -> Result<Option<Web>> {
        self.asked = None;
        if !link.free() || link.replica().role()? != Some(Role::Manage) {
            return Ok(None);
        }
        if let Some(now) = &self.now {
            let id = now.public().id();
            let mut all = members(link)?;
            if all.iter().any(|(k, _)| k.id() == id) {
                let list = link.replica().list()?;
                if self.written != Some(list) {
                    self.asked = Some(Asked::Put(list));
                    return Ok(Some(now.put(rng, &link.replica().group(), &list)?.into()));
                }
            } else if link.replica().knew(&id) {
                // Taken out, because it or a device that knew it was lost.
                self.old.extend(self.now.take());
                self.written = None;
                self.save(vault, s)?;
            } else {
                all.retain(|(_, r)| *r != Role::Spare);
                all.push((now.public().clone(), Role::Spare));
                link.change(vault, s, rng, all, History::All)?;
                return Ok(None);
            }
        }
        let Some(old) = self.old.first() else {
            return Ok(None);
        };
        self.asked = Some(Asked::Delete);
        Ok(Some(old.delete().into()))
    }

    pub fn answered<S: Storage, C: CheckpointStore>(&mut self, vault: &Vault<S, C>, s: &Session, status: u16) -> Result<Outcome> {
        match (self.asked.take().ok_or(SyncError::Refused)?, status) {
            (Asked::Put(list), 200) => self.written = Some(list),
            // Gone, or never there. Not ours: nothing that this device could do.
            (Asked::Delete, 204 | 404 | 403) => _ = self.old.remove(0),
            (_, 429 | 500..=599) => return Ok(Outcome::Later),
            _ => return Err(SyncError::Refused),
        }
        self.save(vault, s)?;
        Ok(Outcome::More)
    }
}

/// On the new device. Drop it when the vault is locked.
///
/// The link is on the disk before anything is sent, so whatever happens in between, the same device comes in
/// when the owner starts again.
pub struct Entering {
    folder: PathBuf,
    role: Role,
    opening: Option<Opening>,
    inside: Option<Inside>,
    asked: Option<Request>,
}

struct Inside {
    spare: Spare,
    list: Digest,
    /// As the spare.
    client: Client,
    link: Link,
}

impl Link {
    /// The devices without this one. With one that managed, the Secret Key goes too, as it may have been kept there.
    pub fn without(&self, device: &Digest) -> Result<Option<Vec<(PublicKeys, Role)>>> {
        let Some(gone) = self.replica().members()?.find(|(id, _)| *id == device).map(|(_, m)| m.role) else {
            return Ok(None);
        };
        let mut all = members(self)?;
        all.retain(|(k, r)| k.id() != *device && (gone != Role::Manage || *r != Role::Spare));
        Ok(Some(all))
    }

    fn enter<S: Storage, C: CheckpointStore>(folder: &Path, vault: &Vault<S, C>, s: &Session, rng: &dyn Entropy, group: Digest, list: Digest) -> Result<Self> {
        let device = match Self::open(folder, vault, s)? {
            Opened::Link(l) if l.replica().joined() => {
                return Err(SyncError::Vault(VaultError::AlreadyExists));
            }
            // Begun before, and maybe in the list already.
            Opened::Link(l) if l.replica().group() == group => l.replica().device().again()?,
            _ => Device::generate(rng)?,
        };
        Self::leave(folder)?;
        let id = vault.identity(s).map_err(SyncError::Vault)?.vault;
        Self::begin(folder, vault, s, Scope::Own, Client::enter(device, group, list, id))
    }
}

impl Entering {
    /// Slow. `folder` is where the link will be. The role is what this device shall have.
    pub fn new(folder: &Path, role: Role, secret: SecretKey, password: &[u8]) -> Result<Self> {
        Ok(Self { folder: folder.into(), role, opening: Some(Opening::new(secret, password)?), inside: None, asked: None })
    }

    pub fn request(&mut self) -> Result<Web> {
        if let Some(o) = &self.opening {
            return Ok(o.request().into());
        }
        let r = self.inside.as_ref().ok_or(SyncError::Refused)?.client.request()?;
        let copy =
            Request { group: r.group.clone(), at: r.at, more: String::new(), pass: r.pass.clone(), send: r.send.as_ref().map(|p| Post { access: p.access.clone(), body: vec![] }) };
        self.asked = Some(copy);
        Ok(r.into())
    }

    /// `Unknown`: there is no such Secret Key, or the password is another one. `Shut`: the Secret Key is no
    /// longer in use. `Quiet`: this device is in, and `finish` gives its link.
    pub fn answered<S: Storage, C: CheckpointStore>(&mut self, vault: &Vault<S, C>, s: &Session, rng: &dyn Entropy, status: u16, body: &[u8]) -> Result<Outcome> {
        if let Some(opening) = self.opening.take_if(|_| status == 200) {
            let Reached { spare, group, list } = opening.open(body)?;
            let link = Link::enter(&self.folder, vault, s, rng, group, list)?;
            let id = vault.identity(s).map_err(SyncError::Vault)?.vault;
            let client = Client::enter(spare.device()?, group, list, id);
            self.inside = Some(Inside { spare, list, client, link });
            return Ok(Outcome::More);
        }
        if self.opening.is_some() {
            return match status {
                404 => Ok(Outcome::Unknown),
                429 | 500..=599 => Ok(Outcome::Later),
                _ => Err(SyncError::Refused),
            };
        }
        let (Some(asked), Some(i)) = (self.asked.take(), &mut self.inside) else {
            return Err(SyncError::Refused);
        };
        let outcome = i.client.answered(&asked, status, body)?;
        // Nothing of this client is ever stored.
        (_, _) = (i.client.fresh(), i.client.whole());
        if outcome != Outcome::Quiet {
            // The group is gone, so this Secret Key is of no use either.
            return Ok(if outcome == Outcome::Unknown { Outcome::Shut } else { outcome });
        }
        let replica = i.client.replica();
        let me = i.link.replica().me();
        // Not joined: the server shows less than there was when the box was written.
        let mut all: Vec<_> = replica.members()?.map(|(_, m)| (m.keys.clone(), m.role)).collect();
        if all.iter().any(|(k, _)| k.id() == me) {
            return Ok(Outcome::Quiet);
        }
        if replica.role()? != Some(Role::Spare) || replica.knew(&me) {
            return Ok(Outcome::Shut);
        }
        all.push((i.link.replica().device().public().clone(), self.role));
        i.client.change(rng, all, History::All)?;
        Ok(Outcome::More)
    }

    /// After `Quiet`. A device that manages the others keeps the Secret Key too.
    pub fn finish<S: Storage, C: CheckpointStore>(self, vault: &Vault<S, C>, s: &Session) -> Result<Link> {
        let i = self.inside.ok_or(SyncError::Refused)?;
        if self.role == Role::Manage {
            let kept = Spares { path: Spares::path(&self.folder), now: Some(i.spare), written: Some(i.list), old: vec![], asked: None };
            kept.save(vault, s)?;
        }
        Ok(i.link)
    }
}
