//! Plaintext structures. They exist only encrypted at rest and never implement Debug.

use crate::cbor::{Reader, Writer};
use std::collections::BTreeMap;
use vault_types::*;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

pub(crate) const ITEM_SCHEMA: u64 = 0;
pub(crate) const MANIFEST_SCHEMA: u64 = 1;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum ItemKind {
    Login = 1,
    Note = 2,
    ApiToken = 3,
    SshKey = 4,
}

#[derive(Zeroize, ZeroizeOnDrop)]
pub struct ItemPayload {
    #[zeroize(skip)]
    pub kind: ItemKind,
    pub title: String,
    pub username: String,
    pub secret: String,
    /// Raw TOTP seed; empty when unused.
    pub totp_seed: Vec<u8>,
    pub urls: Vec<String>,
    pub notes: String,
}

impl ItemPayload {
    pub fn new(kind: ItemKind, title: &str) -> Self {
        Self {
            kind,
            title: title.into(),
            username: String::new(),
            secret: String::new(),
            totp_seed: Vec::new(),
            urls: Vec::new(),
            notes: String::new(),
        }
    }

    pub fn encode(&self) -> Result<Zeroizing<Vec<u8>>> {
        let short = |s: &str| s.len() <= limits::SHORT_FIELD;
        let sizes = [self.title.len(), self.username.len(), self.secret.len(), self.totp_seed.len(), self.notes.len()];
        let size = sizes.iter().sum::<usize>() + self.urls.iter().map(|u| u.len() + 5).sum::<usize>() + 64;
        if !short(&self.title)
            || !short(&self.username)
            || self.totp_seed.len() > limits::SHORT_FIELD
            || self.urls.len() > limits::URLS
            || !self.urls.iter().all(|u| short(u))
            || size > limits::ITEM_PLAIN
        {
            return Err(VaultError::ResourceLimit);
        }
        // Sized up front: a growing buffer would leave unwiped copies behind.
        let mut w = Writer::with_capacity(size);
        w.map(7).f(0).u64(self.kind as u64).f(1).text(&self.title).f(2).text(&self.username);
        w.f(3).text(&self.secret).f(4).bytes(&self.totp_seed).f(5).array(self.urls.len());
        for u in &self.urls {
            w.text(u);
        }
        w.f(6).text(&self.notes);
        Ok(w.finish())
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader::new(bytes, limits::ITEM_PLAIN)?;
        r.map(7)?;
        let kind = match r.f(0)?.u64()? {
            1 => ItemKind::Login,
            2 => ItemKind::Note,
            3 => ItemKind::ApiToken,
            4 => ItemKind::SshKey,
            _ => return Err(VaultError::UnsupportedFormat),
        };
        let mut p = Self::new(kind, r.f(1)?.text(limits::SHORT_FIELD)?);
        p.username = r.f(2)?.text(limits::SHORT_FIELD)?.into();
        p.secret = r.f(3)?.text(limits::ITEM_PLAIN)?.into();
        p.totp_seed = r.f(4)?.bytes(limits::SHORT_FIELD)?.into();
        for _ in 0..r.f(5)?.array(limits::URLS)? {
            p.urls.push(r.text(limits::SHORT_FIELD)?.into());
        }
        p.notes = r.f(6)?.text(limits::ITEM_PLAIN)?.into();
        r.end()?;
        Ok(p)
    }
}

#[derive(Clone, Copy)]
pub struct Entry {
    pub item_epoch: u64,
    pub item_key: KeyId,
    pub item_key_digest: Digest,
    pub revision: RevisionId,
    pub content_key: KeyId,
    pub version_digest: Digest,
}

/// Lets a retried request return its first result instead of writing twice.
#[derive(Clone, Copy)]
pub struct Receipt {
    pub request: RequestId,
    pub intent: [u8; 32],
    pub item: ItemId,
    pub revision: RevisionId,
}

/// What could be said about a backup's age when it was read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum Freshness {
    /// Nothing independent to compare with. It may be old.
    Unknown = 0,
    MatchesKnown = 1,
    /// Not the last state this device saw: older, or from elsewhere.
    DiffersFromKnown = 2,
}

/// Where a restored vault came from. Kept encrypted, so an uncertain origin is not forgotten.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Origin {
    pub vault: VaultId,
    pub commit: CommitId,
    pub head: Digest,
    pub freshness: Freshness,
}

#[derive(Clone)]
pub struct Manifest {
    pub bootstrap: Digest,
    pub items: BTreeMap<ItemId, Entry>,
    /// Oldest first, bounded.
    pub receipts: Vec<Receipt>,
    pub origin: Option<Origin>,
}

impl Manifest {
    pub fn encode(&self) -> Result<Zeroizing<Vec<u8>>> {
        if self.items.len() > limits::ITEMS || self.receipts.len() > limits::RECEIPTS {
            return Err(VaultError::ResourceLimit);
        }
        let mut w = Writer::with_capacity(256 + self.items.len() * 160 + self.receipts.len() * 96);
        w.map(4).f(0).bytes(&self.bootstrap.0).f(1).array(self.items.len());
        for (id, e) in &self.items {
            w.map(7).f(0).bytes(&id.0).f(1).u64(e.item_epoch).f(2).bytes(&e.item_key.0);
            w.f(3).bytes(&e.item_key_digest.0).f(4).bytes(&e.revision.0);
            w.f(5).bytes(&e.content_key.0).f(6).bytes(&e.version_digest.0);
        }
        w.f(2).array(self.receipts.len());
        for x in &self.receipts {
            w.map(4).f(0).bytes(&x.request.0).f(1).bytes(&x.intent);
            w.f(2).bytes(&x.item.0).f(3).bytes(&x.revision.0);
        }
        w.f(3).array(self.origin.iter().len());
        if let Some(o) = &self.origin {
            w.map(4).f(0).bytes(&o.vault.0).f(1).bytes(&o.commit.0).f(2).bytes(&o.head.0).f(3).u64(o.freshness as u64);
        }
        Ok(w.finish())
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let mut r = Reader::new(bytes, limits::MANIFEST)?;
        r.map(4)?;
        let bootstrap = Digest(r.f(0)?.fixed()?);
        let mut items = BTreeMap::new();
        for _ in 0..r.f(1)?.array(limits::ITEMS)? {
            r.map(7)?;
            let id = ItemId(r.f(0)?.fixed()?);
            if items.last_key_value().is_some_and(|(last, _)| *last >= id) {
                return Err(VaultError::IntegrityFailure);
            }
            let entry = Entry {
                item_epoch: r.f(1)?.u64()?,
                item_key: KeyId(r.f(2)?.fixed()?),
                item_key_digest: Digest(r.f(3)?.fixed()?),
                revision: RevisionId(r.f(4)?.fixed()?),
                content_key: KeyId(r.f(5)?.fixed()?),
                version_digest: Digest(r.f(6)?.fixed()?),
            };
            items.insert(id, entry);
        }
        let mut receipts = Vec::new();
        for _ in 0..r.f(2)?.array(limits::RECEIPTS)? {
            r.map(4)?;
            receipts.push(Receipt {
                request: RequestId(r.f(0)?.fixed()?),
                intent: r.f(1)?.fixed()?,
                item: ItemId(r.f(2)?.fixed()?),
                revision: RevisionId(r.f(3)?.fixed()?),
            });
        }
        let origin = match r.f(3)?.array(1)? {
            0 => None,
            _ => {
                r.map(4)?;
                Some(Origin {
                    vault: VaultId(r.f(0)?.fixed()?),
                    commit: CommitId(r.f(1)?.fixed()?),
                    head: Digest(r.f(2)?.fixed()?),
                    freshness: match r.f(3)?.u64()? {
                        0 => Freshness::Unknown,
                        1 => Freshness::MatchesKnown,
                        2 => Freshness::DiffersFromKnown,
                        _ => return Err(VaultError::UnsupportedFormat),
                    },
                })
            }
        };
        r.end()?;
        Ok(Self { bootstrap, items, receipts, origin })
    }
}
