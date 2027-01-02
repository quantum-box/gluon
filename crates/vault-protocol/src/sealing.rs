//! Sealing and opening individual objects. Every opening states what it expects to find.

use vault_crypto::*;
use vault_format::*;
use vault_store::{Object, Storage};
use vault_types::*;

pub(crate) const ROOT_EPOCH: u64 = 1;
pub(crate) const MANIFEST_MAX: usize = limits::MANIFEST + 1024;
pub(crate) const ITEM_KEY_MAX: usize = 1024;

/// What the user presents to open a vault. Either one is enough on its own.
#[derive(Clone, Copy)]
pub enum Credential<'a> {
    Password(&'a [u8]),
    Recovery(&'a Key<RecoverySecret>),
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Route {
    Password,
    Recovery,
    /// Not a `Credential`: it gives the working keys and never the root key.
    Passkey,
}

impl Credential<'_> {
    pub fn route(&self) -> Route {
        match self {
            Self::Password(_) => Route::Password,
            Self::Recovery(_) => Route::Recovery,
        }
    }
}

pub(crate) struct RootKeys {
    pub items: Key<ItemWrap>,
    pub manifest: Key<ManifestWrap>,
}

pub(crate) fn root_keys(root: &Key<RootSeed>, id: &VaultIdentity) -> RootKeys {
    RootKeys {
        items: root.derive(&derive_info(ItemWrap::DERIVE, id, ROOT_EPOCH, None)),
        manifest: root.derive(&derive_info(ManifestWrap::DERIVE, id, ROOT_EPOCH, None)),
    }
}

fn password_wrap(c: &SlotContext, output: &Key<PasswordOutput>) -> Key<PasswordWrap> {
    output.derive(&derive_info(PasswordWrap::DERIVE, &c.identity, c.root_epoch, Some(c.slot)))
}

pub(crate) fn password_kek(c: &SlotContext, kdf: KdfProfile, salt: &[u8; 16], password: &[u8]) -> Result<Key<PasswordWrap>> {
    Ok(password_wrap(c, &hash_password(kdf, password, salt)?))
}

pub(crate) fn recovery_kek(c: &SlotContext, secret: &Key<RecoverySecret>) -> Key<RecoveryWrap> {
    secret.derive(&derive_info(RecoveryWrap::DERIVE, &c.identity, c.root_epoch, Some(c.slot)))
}

/// Slow for a password, by design.
pub(crate) fn open_root(b: &Bootstrap, credential: Credential<'_>) -> Result<Key<RootSeed>> {
    open_root_hinted(b, credential).map(|(root, _)| root)
}

/// With what tells another device about a password that was right.
pub(crate) fn open_root_hinted(b: &Bootstrap, credential: Credential<'_>) -> Result<(Key<RootSeed>, Option<PasswordHint>)> {
    for s in &b.slots {
        let (c, aad) = (&s.context, s.context.aad());
        let opened = match (&c.kind, credential) {
            (SlotKind::Password { kdf, salt }, Credential::Password(p)) => {
                let output = hash_password(*kdf, p, salt)?;
                password_wrap(c, &output).unwrap_key(&aad, &s.root).map(|root| (root, Some(PasswordHint::new(&output, salt))))
            }
            (SlotKind::Recovery, Credential::Recovery(r)) => recovery_kek(c, r).unwrap_key(&aad, &s.root).map(|root| (root, None)),
            _ => continue,
        };
        return opened.map_err(|_| VaultError::UnlockFailed);
    }
    Err(VaultError::RecoveryNotConfigured) // a password slot always exists
}

fn object(kind: ObjectKind, envelope: Vec<u8>) -> Object {
    Object { digest: digest(kind, &envelope), envelope }
}

pub(crate) fn seal_manifest(rng: &dyn Entropy, kek: &Key<ManifestWrap>, context: ManifestContext, m: &Manifest) -> Result<Object> {
    let cek: Key<ManifestCek> = Key::generate(rng)?;
    let key = kek.wrap(rng, &context.wrap_aad(), &cek)?;
    let payload = cek.seal(rng, &context.payload_aad(), &m.encode()?)?;
    Ok(object(ObjectKind::Manifest, ManifestEnvelope { context, key, payload }.encode()))
}

pub(crate) fn expect_digest(kind: ObjectKind, bytes: &[u8], want: &Digest) -> Result<()> {
    if digest(kind, bytes) == *want { Ok(()) } else { Err(VaultError::IntegrityFailure) }
}

pub(crate) fn open_manifest(kek: &Key<ManifestWrap>, id: &VaultIdentity, head: &Digest, bytes: &[u8]) -> Result<(ManifestContext, Manifest)> {
    expect_digest(ObjectKind::Manifest, bytes, head)?;
    let e = ManifestEnvelope::decode(bytes)?;
    if e.context.identity != *id || e.context.root_epoch != ROOT_EPOCH {
        return Err(VaultError::IntegrityFailure);
    }
    let cek: Key<ManifestCek> = kek.unwrap_key(&e.context.wrap_aad(), &e.key)?;
    let plain = cek.open(&e.context.payload_aad(), &e.payload)?;
    Ok((e.context, Manifest::decode(&plain)?))
}

pub(crate) struct ItemKey {
    pub context: ItemKeyContext,
    pub kek: Key<ItemKek>,
    pub digest: Digest,
}

pub(crate) fn open_item_key(wrap: &Key<ItemWrap>, identity: VaultIdentity, item: ItemId, e: &Entry, bytes: &[u8]) -> Result<ItemKey> {
    expect_digest(ObjectKind::ItemKey, bytes, &e.item_key_digest)?;
    let want = ItemKeyContext { identity, item, item_epoch: e.item_epoch, item_key: e.item_key };
    let env = ItemKeyEnvelope::decode(bytes)?;
    if env.context != want {
        return Err(VaultError::IntegrityFailure);
    }
    Ok(ItemKey { context: want, kek: wrap.unwrap_key(&want.aad(), &env.key)?, digest: e.item_key_digest })
}

pub(crate) fn open_version(key: &ItemKey, e: &Entry, bytes: &[u8]) -> Result<ItemPayload> {
    expect_digest(ObjectKind::ItemVersion, bytes, &e.version_digest)?;
    let env = ItemVersionEnvelope::decode(bytes)?;
    let schema = env.context.schema; // vouched for by the digest, and part of what is authenticated below
    let want = ContentContext { key: key.context, revision: e.revision, content_key: e.content_key, schema };
    if env.context != want {
        return Err(VaultError::IntegrityFailure);
    }
    let cek: Key<ItemCek> = key.kek.unwrap_key(&want.wrap_aad(), &env.key)?;
    ItemPayload::decode(schema, unpad(&cek.open(&want.payload_aad(), &env.payload)?)?)
}

pub(crate) fn read_item(store: &impl Storage, wrap: &Key<ItemWrap>, id: VaultIdentity, item: ItemId, e: &Entry) -> Result<ItemPayload> {
    let key = open_item_key(wrap, id, item, e, &store.object(&e.item_key_digest, ITEM_KEY_MAX)?)?;
    open_version(&key, e, &store.object(&e.version_digest, limits::ITEM_ENVELOPE)?)
}

pub(crate) fn new_item_key(rng: &dyn Entropy, wrap: &Key<ItemWrap>, identity: VaultIdentity, item: ItemId) -> Result<(ItemKey, Object)> {
    let context = ItemKeyContext { identity, item, item_epoch: 1, item_key: KeyId(random(rng)?) };
    let kek: Key<ItemKek> = Key::generate(rng)?;
    let key = wrap.wrap(rng, &context.aad(), &kek)?;
    let o = object(ObjectKind::ItemKey, ItemKeyEnvelope { context, key }.encode());
    Ok((ItemKey { context, kek, digest: o.digest }, o))
}

/// Always a fresh revision, content key and nonces, even for identical content. `schema` is the payload's own.
pub(crate) fn seal_version(rng: &dyn Entropy, key: &ItemKey, schema: u64, plain: &[u8]) -> Result<(Entry, Object)> {
    let context =
        ContentContext { key: key.context, revision: RevisionId(random(rng)?), content_key: KeyId(random(rng)?), schema };
    let cek: Key<ItemCek> = Key::generate(rng)?;
    let env = ItemVersionEnvelope {
        context,
        key: key.kek.wrap(rng, &context.wrap_aad(), &cek)?,
        payload: cek.seal(rng, &context.payload_aad(), &pad(plain)?)?,
    };
    let o = object(ObjectKind::ItemVersion, env.encode());
    let entry = Entry {
        item_epoch: key.context.item_epoch,
        item_key: key.context.item_key,
        item_key_digest: key.digest,
        revision: context.revision,
        content_key: context.content_key,
        version_digest: o.digest,
    };
    Ok((entry, o))
}
