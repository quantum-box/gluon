//! Reading requests and writing replies.

use super::*;
use vault_import::Left;
use zeroize::Zeroize;

/// A malformed request is the caller's mistake and must not look like a damaged vault.
pub(crate) struct Request<'a>(Reader<'a>);

impl<'a> Request<'a> {
    pub fn new(bytes: &'a [u8]) -> Outcome<Self> {
        Reader::new(bytes, MESSAGE_MAX).map(Self).map_err(bad)
    }
    /// An array of exactly `n`.
    pub fn tuple(&mut self, n: usize) -> Outcome<()> {
        if self.array(n)? == n { Ok(()) } else { Err(Code::BadRequest) }
    }
    pub fn array(&mut self, max: usize) -> Outcome<usize> {
        self.0.array(max).map_err(bad)
    }
    pub fn u64(&mut self) -> Outcome<u64> {
        self.0.u64().map_err(bad)
    }
    pub fn index(&mut self) -> Outcome<usize> {
        usize::try_from(self.u64()?).map_err(|_| Code::BadRequest)
    }
    pub fn flag(&mut self) -> Outcome<bool> {
        match self.u64()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(Code::BadRequest),
        }
    }
    /// Empty stands for the place used before there were several.
    pub fn place(&mut self) -> Outcome<Option<PlaceId>> {
        match self.0.bytes(16).map_err(bad)? {
            [] => Ok(None),
            b => Ok(Some(PlaceId(b.try_into().map_err(|_| Code::BadRequest)?))),
        }
    }
    pub fn device_secret(&mut self) -> Outcome<Key<DeviceSecret>> {
        Key::from_bytes(self.0.bytes(32).map_err(bad)?).map_err(bad)
    }
    pub fn id(&mut self) -> Outcome<[u8; 16]> {
        self.0.fixed().map_err(bad)
    }
    /// Too long is reported as such: a person may have typed it.
    pub fn text(&mut self, max: usize) -> Outcome<&'a str> {
        self.0.text(max).map_err(|e| if e == VaultError::ResourceLimit { Code::ResourceLimit } else { Code::BadRequest })
    }
    pub fn some<T>(&mut self, read: impl FnOnce(&mut Self) -> Outcome<T>) -> Outcome<Option<T>> {
        if self.array(1)? == 1 { read(self).map(Some) } else { Ok(None) }
    }
    pub fn wanted(&mut self) -> Outcome<Wanted> {
        match self.u64()? {
            1 => Ok(Wanted::Password),
            2 => Ok(Wanted::Code),
            _ => Err(Code::BadRequest),
        }
    }
    /// Where something is to be filled in, and whether the browser told us its scheme and port.
    /// None if nothing may ever be filled in there.
    pub fn page(&mut self) -> Outcome<(Option<Origin>, bool)> {
        let named = self.u64()?;
        let page = self.text(limits::ITEM_PLAIN)?; // addresses can be long
        match named {
            1 => Ok((parse_origin(page, true), true)),
            2 => Ok((from_safari_domain(page), false)),
            _ => Err(Code::BadRequest),
        }
    }
    pub fn end(self) -> Outcome<()> {
        self.0.end().map_err(bad)
    }
    pub fn nothing(mut self) -> Outcome<()> {
        self.tuple(0)?;
        self.end()
    }
}

fn bad(_: VaultError) -> Code {
    Code::BadRequest
}

/// `room` is the size of the variable parts, reserved so that no secret is copied by growing.
pub(crate) fn reply(n: usize, room: usize, write: impl FnOnce(&mut Writer)) -> Outcome<Reply> {
    let mut w = Writer::with_capacity(room + 64);
    w.array(n);
    write(&mut w);
    Ok(w.finish())
}

pub(crate) fn confirmed(yes: bool) -> Outcome<Reply> {
    reply(1, 8, |w| _ = w.u64(yes.into()))
}

pub(crate) fn saved(item: ItemId, s: Saved) -> Outcome<Reply> {
    reply(3, 64, |w| _ = w.bytes(&item.0).bytes(&s.revision.0).u64(s.anchored.into()))
}

pub(crate) fn report(r: &Report) -> Outcome<Reply> {
    reply(2, 32, |w| _ = w.u64(r.items as u64).u64(freshness_number(r.freshness)))
}

pub(crate) fn status_number(s: Status) -> u64 {
    match s {
        Status::Normal => 0,
        Status::Unconfirmed => 1,
        Status::Interrupted => 2,
        Status::Replaced => 3,
    }
}

pub(crate) fn freshness_number(f: Freshness) -> u64 {
    f as u64
}

pub(crate) fn left_number(l: Left) -> u64 {
    match l {
        Left::File => 1,
        Left::OldPassword => 2,
        Left::CodeAsField => 3,
        Left::ExtraCode => 4,
        Left::UnknownField => 5,
        Left::Tag => 6,
        Left::ItemTooLarge => 7,
        Left::UnreadableItem => 8,
    }
}

pub(crate) fn kind(n: u64) -> Outcome<ItemKind> {
    match n {
        1 => Ok(ItemKind::Login),
        2 => Ok(ItemKind::Note),
        3 => Ok(ItemKind::ApiToken),
        4 => Ok(ItemKind::SshKey),
        _ => Err(Code::BadRequest),
    }
}

/// `[id, revision, kind, title, username, sites, has secret, has notes, has code, fields, passkeys]` each.
/// Kind 0 is an item that cannot be read. It must not keep the owner from all the others.
pub(crate) fn list(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Reply> {
    let ids = vault.items(s)?;
    let mut w = Writer::with_capacity(16 + ids.len() * 512);
    w.array(ids.len());
    for id in ids {
        let (revision, p) = match vault.read(s, id) {
            Err(VaultError::IntegrityFailure | VaultError::UnsupportedFormat | VaultError::ResourceLimit) => {
                w.array(11).bytes(&id.0).bytes(&vault.revision(s, id)?.0).u64(0).text("").text("").array(0);
                w.u64(0).u64(0).u64(0).array(0).array(0);
                continue;
            }
            other => other?,
        };
        w.array(11).bytes(&id.0).bytes(&revision.0).u64(p.kind as u64).text(&p.title).text(&p.username).array(p.urls.len());
        for u in &p.urls {
            w.array(2).text(&u.url).u64(u.whole_site.into());
        }
        w.u64((!p.secret.is_empty()).into()).u64((!p.notes.is_empty()).into()).u64(p.totp.is_some().into()).array(p.fields.len());
        for f in &p.fields {
            w.array(2).text(&f.name).u64(f.hidden.into());
        }
        w.array(p.passkeys.len());
        for k in &p.passkeys {
            w.array(2).text(&k.rp_id).text(&k.user_name);
        }
    }
    Ok(w.finish())
}

/// What a browser asks for.
#[derive(Clone, Copy)]
pub(crate) enum Wanted {
    Password,
    Code,
}

impl Wanted {
    pub fn is_in(self, p: &ItemPayload) -> bool {
        p.kind == ItemKind::Login
            && match self {
                Self::Password => !p.secret.is_empty(),
                Self::Code => p.totp.is_some(),
            }
    }
}

/// The items for one page. One that cannot be read is left out: it could not be filled in either.
pub(crate) fn usable(vault: &Vault<Store, Checkpoints>, s: &Session, wanted: Wanted, page: &Origin) -> Outcome<Reply> {
    let mut found = Vec::new();
    for id in vault.items(s)? {
        let (revision, p) = match vault.read(s, id) {
            Err(VaultError::IntegrityFailure | VaultError::UnsupportedFormat | VaultError::ResourceLimit) => continue,
            other => other?,
        };
        if let Some(saved) = fitting(&p.urls, page, true).filter(|_| wanted.is_in(&p)) {
            found.push((id, revision, p, saved));
        }
    }
    reply(found.len(), found.len() * 512, |w| {
        for (id, revision, p, saved) in &found {
            w.array(5).bytes(&id.0).bytes(&revision.0).text(&p.title).text(&p.username).text(&saved.to_string());
        }
    })
}

/// `[title?, username?, secret?, one-time code?, sites?, notes?, fields?, removed passkeys]`.
///
/// What is absent stays as it is, so an editor never needs to hold secrets it does not change.
/// A field is `[name, hidden, old position?, value?]`: exactly one of the last two is given.
pub(crate) fn change(r: &mut Request<'_>, p: &mut ItemPayload) -> Outcome<()> {
    r.tuple(8)?;
    for to in [&mut p.title, &mut p.username, &mut p.secret] {
        if let Some(text) = r.some(|r| r.text(limits::ITEM_PLAIN))? {
            to.zeroize();
            *to = text.into();
        }
    }
    if let Some(text) = r.some(|r| r.text(limits::SHORT_FIELD))? {
        p.totp = if text.is_empty() { None } else { Some(parse_totp(text).ok_or(Code::BadOneTimeCode)?) };
    }
    if let Some(n) = r.some(|r| r.array(limits::URLS))? {
        let old = std::mem::take(&mut p.urls);
        for _ in 0..n {
            r.tuple(2)?;
            let site = Site { url: r.text(limits::SHORT_FIELD)?.into(), whole_site: r.flag()? };
            // An import may have brought addresses that never match. Those may stay, but not be added.
            if !old.contains(&site) && !is_valid(&site, true) {
                return Err(Code::BadSite);
            }
            p.urls.push(site);
        }
    }
    if let Some(text) = r.some(|r| r.text(limits::ITEM_PLAIN))? {
        p.notes.zeroize();
        p.notes = text.into();
    }
    if let Some(n) = r.some(|r| r.array(limits::FIELDS))? {
        let mut old: Vec<Option<Field>> = p.fields.drain(..).map(Some).collect();
        for _ in 0..n {
            r.tuple(4)?;
            let (name, hidden) = (r.text(limits::SHORT_FIELD)?, r.flag()?);
            let (from, value) = (r.some(Request::index)?, r.some(|r| r.text(limits::ITEM_PLAIN))?);
            let mut f = match (from, value) {
                (Some(i), None) => old.get_mut(i).and_then(Option::take).ok_or(Code::BadRequest)?,
                (None, Some(v)) => Field { name: String::new(), value: v.into(), hidden },
                _ => return Err(Code::BadRequest),
            };
            (f.name, f.hidden) = (name.into(), hidden);
            p.fields.push(f);
        }
    }
    let gone = (0..r.array(limits::PASSKEYS)?).map(|_| r.index()).collect::<Outcome<Vec<_>>>()?;
    if gone.iter().any(|i| *i >= p.passkeys.len()) {
        return Err(Code::BadRequest);
    }
    if !gone.is_empty() {
        // Copied rather than moved: the old list then wipes every key it held, also the kept ones.
        let mut kept = Vec::with_capacity(p.passkeys.len());
        for (_, k) in p.passkeys.iter().enumerate().filter(|(i, _)| !gone.contains(i)) {
            kept.push(Passkey {
                rp_id: k.rp_id.clone(),
                credential_id: k.credential_id.clone(),
                user_handle: k.user_handle.clone(),
                user_name: k.user_name.clone(),
                private_key: k.private_key,
            });
        }
        p.passkeys = kept;
    }
    Ok(())
}
