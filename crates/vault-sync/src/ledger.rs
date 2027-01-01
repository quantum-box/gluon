//! What the local vault and the group last agreed on, so that a change on either side can be told from a
//! difference that was always there.
//!
//! The vault stays the only place that the owner works in. `look` compares it with the replica and says what
//! to bring in, what to send, and what only a person can settle. It can stop anywhere and be asked again: what
//! is the same on both sides counts as agreed, however it came there.

use crate::wire::Envelope;
use crate::*;
use std::collections::{BTreeMap, BTreeSet};
use vault_format::cbor::Reader;
use vault_types::{ItemId, VaultId};

/// The vault as this device has it now. The bytes must always come out the same for the same item.
pub trait Local {
    fn vault(&self) -> VaultId;
    /// Counts the changes of the vault, so that an older copy of it is noticed.
    fn sequence(&self) -> u64;
    fn items(&self) -> Result<Vec<ItemId>, VaultError>;
    fn read(&self, item: ItemId) -> Result<Zeroizing<Vec<u8>>, VaultError>;
}

#[derive(Default)]
pub struct Plan {
    /// Save these in the vault, or delete them where there is nothing. Only over what `look` has seen: if the
    /// owner has changed the item since, look again.
    pub bring: Vec<(ItemId, Option<Zeroizing<Vec<u8>>>)>,
    /// Changed here, and nobody else has it yet.
    pub send: Vec<ItemId>,
    /// Several versions that nothing replaced. The vault keeps its own until the owner has chosen.
    pub conflicts: Vec<ItemId>,
    /// Damaged here. They are neither sent, nor replaced, nor taken for deleted.
    pub unreadable: Vec<ItemId>,
}

/// The default is for an item that neither side ever had.
#[derive(Default, Clone, PartialEq, Eq)]
struct Agreed {
    versions: Vec<VersionId>,
    /// `None`: not in the vault.
    content: Option<Digest>,
}

struct Sent {
    message: Vec<u8>,
    /// What it says of the items in it, in their order, as the vault has it or had it when last agreed. Empty for a choice between versions, which says
    /// nothing about the vault.
    items: Vec<(ItemId, Option<Digest>)>,
}

/// Keep it sealed: it has digests of contents, and short contents can be guessed from those.
pub struct Ledger {
    group: Digest,
    vault: VaultId,
    sequence: u64,
    agreed: BTreeMap<ItemId, Agreed>,
    sent: Option<Sent>,
}

fn content_digest(content: &[u8]) -> Digest {
    hash("gluon-sync-content", &[content])
}

/// Of a whole stored ledger: every item with some versions, and a message.
const LEDGER: usize = 32 * 1024 * 1024;

impl Ledger {
    pub fn new(replica: &Replica, vault: VaultId) -> Self {
        Self { group: replica.group(), vault, sequence: 0, agreed: BTreeMap::new(), sent: None }
    }

    /// Compares both sides. Changes only what is known to be agreed.
    pub fn look(&mut self, replica: &Replica, local: &dyn Local) -> Result<Plan> {
        self.arrived(replica)?;
        if self.vault != local.vault() || local.sequence() < self.sequence {
            // Another vault, or an older one from a backup. What is missing in it was not deleted by anybody.
            self.agreed.clear();
            if let Some(s) = &mut self.sent {
                s.items.clear();
            }
        }
        (self.vault, self.sequence) = (local.vault(), local.sequence());

        let here: BTreeSet<ItemId> = local.items().map_err(SyncError::Vault)?.into_iter().collect();
        let there: BTreeMap<ItemId, &[Version]> = replica.items()?.map(|(i, v)| (*i, v)).collect();
        let all: BTreeSet<ItemId> = here.iter().chain(there.keys()).chain(self.agreed.keys()).copied().collect();
        let mut plan = Plan::default();
        for item in all {
            let mine = match here.contains(&item).then(|| local.read(item)).transpose() {
                Ok(c) => c.map(|c| content_digest(&c)),
                Err(VaultError::IntegrityFailure) => {
                    plan.unreadable.push(item);
                    continue;
                }
                Err(e) => return Err(SyncError::Vault(e)),
            };
            let versions = there.get(&item).copied().unwrap_or_default();
            let digests: Vec<_> = versions.iter().map(|v| v.content.as_ref().map(|c| content_digest(c))).collect();
            let same: Vec<_> = versions.iter().zip(&digests).filter(|(_, d)| **d == mine).map(|(v, _)| v.id).collect();
            let conflict = digests.iter().any(|d| *d != digests[0]);
            if conflict {
                plan.conflicts.push(item);
            }
            // Written again without a change, for someone who came later. What was agreed still is.
            if let Some(a) = self.agreed.get_mut(&item) {
                let again = versions.iter().zip(&digests).filter(|(v, d)| **d == a.content && !a.versions.contains(&v.id));
                a.versions.extend(again.map(|(v, _)| v.id).collect::<Vec<_>>());
            }
            if !same.is_empty() {
                self.agreed.insert(item, Agreed { versions: same, content: mine });
            } else if self.agreed.get(&item).and_then(|a| a.content) != mine {
                plan.send.push(item);
            } else if let (false, Some(v)) = (conflict, versions.first()) {
                plan.bring.push((item, v.content.clone()));
            }
        }
        Ok(plan)
    }

    /// The next message to send, if there is one. Store the ledger before sending it. The same bytes come back
    /// until the message has arrived in the replica or is withdrawn, since two with one number would look like
    /// a copied device. One message may not have room for everything: look again when it has arrived.
    pub fn next(&mut self, rng: &dyn Entropy, replica: &Replica, local: &dyn Local, plan: &Plan) -> Result<Option<Vec<u8>>> {
        self.arrived(replica)?;
        if let Some(s) = &self.sent {
            return Ok(Some(s.message.clone()));
        }
        // The owner may have gone on since `look`. What is sent now has been seen, so a copy from in between is old.
        if self.vault != local.vault() || local.sequence() < self.sequence {
            return Err(SyncError::Refused);
        }
        self.sequence = local.sequence();
        let here: BTreeSet<ItemId> = local.items().map_err(SyncError::Vault)?.into_iter().collect();
        let there: BTreeMap<ItemId, &[Version]> = replica.items()?.map(|(i, v)| (*i, v)).collect();
        let (mut contents, mut size) = (Vec::new(), 0);
        for item in plan.send.iter().take(limits::CHANGE_COUNT) {
            let agreed = self.agreed.get(item).map(|a| &a.versions[..]).unwrap_or_default();
            let mut old: Vec<_> = there.get(item).copied().unwrap_or_default().iter().filter(|v| agreed.contains(&v.id)).collect();
            let content = if old.len() > limits::REPLACES {
                // All say the same. First make them fewer, or those left over would contradict the new content.
                old.truncate(limits::REPLACES);
                old[0].content.clone()
            } else {
                here.contains(item).then(|| local.read(*item)).transpose().map_err(SyncError::Vault)?
            };
            let versions: Vec<_> = old.iter().map(|v| v.id).collect();
            size += content.as_ref().map_or(0, |c| c.len()) + 64 + versions.len() * 48;
            if size > limits::CHANGES - 64 && !contents.is_empty() {
                break;
            }
            contents.push((*item, versions, content));
        }
        if contents.is_empty() {
            return Ok(None);
        }
        let edits: Vec<_> =
            contents.iter().map(|(item, v, c)| Edit { item: *item, replaces: v.clone(), content: c.as_ref().map(|c| &c[..]) }).collect();
        let message = replica.commit(rng, &edits)?;
        let items = contents.iter().map(|(item, _, c)| (*item, c.as_ref().map(|c| content_digest(c)))).collect();
        self.sent = Some(Sent { message: message.clone(), items });
        Ok(Some(message))
    }

    /// The owner has looked at these versions of an item and wants this instead. Once it has arrived, `look`
    /// brings it into the vault. `NotAllowed` while another message is on its way.
    pub fn choose(&mut self, rng: &dyn Entropy, replica: &Replica, choice: Edit<'_>) -> Result<Vec<u8>> {
        self.alone(replica, |r| r.commit(rng, &[choice]))
    }

    /// See `Replica::reissue`. It says nothing about the vault either.
    pub fn reissue(&mut self, rng: &dyn Entropy, replica: &Replica, items: &[ItemId]) -> Result<Vec<u8>> {
        self.alone(replica, |r| r.reissue(rng, items))
    }

    /// See `Replica::tidy`. Nor does this.
    pub(crate) fn tidy(&mut self, rng: &dyn Entropy, replica: &Replica, again: &[VersionId]) -> Result<Vec<u8>> {
        self.alone(replica, |r| r.tidy(rng, again))
    }

    fn alone(&mut self, replica: &Replica, make: impl FnOnce(&Replica) -> Result<Vec<u8>>) -> Result<Vec<u8>> {
        self.arrived(replica)?;
        if self.sent.is_some() {
            return Err(SyncError::NotAllowed);
        }
        let message = make(replica)?;
        self.sent = Some(Sent { message: message.clone(), items: vec![] });
        Ok(message)
    }

    /// The server has said that something else took the place. Only after that, and after receiving what it
    /// was: a message that may still arrive must be sent again as it is.
    pub fn withdraw(&mut self, replica: &Replica) -> Result<()> {
        self.arrived(replica)?;
        self.sent = None;
        Ok(())
    }

    /// If the message on its way is in the replica, its contents are agreed, also if the vault went on since.
    fn arrived(&mut self, replica: &Replica) -> Result<()> {
        if replica.group() != self.group {
            return Err(SyncError::Refused);
        }
        let Some(s) = &self.sent else { return Ok(()) };
        let commit = Envelope::read(&s.message)?.digest;
        if replica.has(&commit) {
            for (index, (item, content)) in s.items.iter().enumerate() {
                let heads = replica.items()?.find(|(i, _)| *i == item).map_or(&[][..], |(_, v)| v);
                let same = heads.iter().filter(|v| v.content.as_ref().map(|c| content_digest(c)) == *content).map(|v| v.id);
                let sent = VersionId { commit, index: index as u64 };
                let versions = BTreeSet::from_iter(same.chain([sent])).into_iter().collect();
                self.agreed.insert(*item, Agreed { versions, content: *content });
            }
            self.sent = None;
        }
        Ok(())
    }

    pub fn encode(&self) -> Zeroizing<Vec<u8>> {
        let mut w = Writer::default();
        w.map(6).f(0).u64(FORMAT).f(1).bytes(&self.group.0).f(2).bytes(&self.vault.0).f(3).u64(self.sequence);
        w.f(4).array(self.agreed.len());
        for (item, a) in &self.agreed {
            w.array(3).bytes(&item.0).bytes(a.content.as_ref().map_or(&[], |d| &d.0)).array(a.versions.len());
            for v in &a.versions {
                w.array(2).bytes(&v.commit.0).u64(v.index);
            }
        }
        w.f(5).array(self.sent.iter().len());
        if let Some(s) = &self.sent {
            w.array(2).bytes(&s.message).array(s.items.len());
            for (item, content) in &s.items {
                w.array(2).bytes(&item.0).bytes(content.as_ref().map_or(&[], |d| &d.0));
            }
        }
        w.finish()
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        Self::read(bytes).map_err(refused)
    }

    fn read(bytes: &[u8]) -> Result<Self, VaultError> {
        let exactly = |r: &mut Reader<'_>, n| {
            if r.array(n)? == n { Ok(()) } else { Err(VaultError::IntegrityFailure) }
        };
        let mut r = Reader::new(bytes, LEDGER)?;
        let fields = r.map_len(usize::MAX)?;
        if r.f(0)?.u64()? != FORMAT {
            return Err(VaultError::UnsupportedFormat);
        }
        let (group, vault, sequence) = (Digest(r.f(1)?.fixed()?), VaultId(r.f(2)?.fixed()?), r.f(3)?.u64()?);
        let mut agreed = BTreeMap::new();
        for _ in 0..r.f(4)?.array(usize::MAX)? {
            exactly(&mut r, 3)?;
            let (item, content) = (ItemId(r.fixed()?), wire::optional(&mut r)?);
            let mut versions = Vec::new();
            for _ in 0..r.array(usize::MAX)? {
                exactly(&mut r, 2)?;
                versions.push(VersionId { commit: Digest(r.fixed()?), index: r.u64()? });
            }
            agreed.insert(item, Agreed { versions, content });
        }
        let mut sent = None;
        if r.f(5)?.array(1)? == 1 {
            exactly(&mut r, 2)?;
            let message = r.bytes(limits::MESSAGE)?.to_vec();
            let mut items = Vec::new();
            for _ in 0..r.array(limits::CHANGE_COUNT)? {
                exactly(&mut r, 2)?;
                items.push((ItemId(r.fixed()?), wire::optional(&mut r)?));
            }
            sent = Some(Sent { message, items });
        }
        r.end()?;
        if fields == 6 { Ok(Self { group, vault, sequence, agreed, sent }) } else { Err(VaultError::IntegrityFailure) }
    }
}
