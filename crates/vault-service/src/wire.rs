//! Reading requests and writing replies.

use super::*;
use vault_format::{Auth, Http, Part as Was, Rule, Shelf};
use vault_use::http::Wanted as WantedRequest;
use vault_use::site::fitting;
use vault_use::reference::{self, Part};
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
    pub fn kept_box(&mut self) -> Outcome<&'a [u8]> {
        self.0.bytes(512).map_err(bad)
    }
    pub fn passkey_secret(&mut self) -> Outcome<Key<PasskeySecret>> {
        let b = self.0.bytes(32).map_err(bad)?;
        // No passkey gives this, but a program that got no answer might.
        if b.iter().all(|x| *x == 0) { Err(Code::BadRequest) } else { Key::from_bytes(b).map_err(bad) }
    }
    pub fn passkey_box(&mut self) -> Outcome<&'a [u8]> {
        self.0.bytes(PasskeyKeys::MAX).map_err(bad)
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
            3 => Ok(Wanted::Card),
            4 => Ok(Wanted::Address),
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
    /// The name a site registered its passkeys under. Only its one normal form: never made to fit.
    pub fn site(&mut self) -> Outcome<&'a str> {
        let site = self.text(limits::SHORT_FIELD)?;
        if is_rp_id(site) { Ok(site) } else { Err(Code::BadSite) }
    }
    /// As the site lists them. They need not be ours.
    pub fn credentials(&mut self) -> Outcome<Vec<Vec<u8>>> {
        (0..self.array(CREDENTIALS)?).map(|_| self.credential().map(Vec::from)).collect()
    }
    pub fn credential(&mut self) -> Outcome<&'a [u8]> {
        self.0.bytes(limits::CREDENTIAL_ID).map_err(bad)
    }
    pub fn digest(&mut self) -> Outcome<Digest> {
        self.0.fixed().map(Digest).map_err(bad)
    }
    /// 32 bytes, as every hash of what the browser asks to have signed.
    pub fn hash(&mut self) -> Outcome<[u8; 32]> {
        self.0.fixed().map_err(bad)
    }
    /// To the SSH agent.
    pub fn message(&mut self) -> Outcome<&'a [u8]> {
        self.0.bytes(limits::SSH_MESSAGE).map_err(bad)
    }
    /// The id is apart, because a new rule has none yet.
    pub fn rule(&mut self) -> Outcome<(Option<RuleId>, Rule)> {
        self.tuple(4)?;
        let id = match self.0.bytes(16).map_err(bad)? {
            [] => None,
            b => Some(RuleId(b.try_into().map_err(|_| Code::BadRequest)?)),
        };
        let (name, per_hour) = (self.text(limits::SHORT_FIELD)?.into(), self.u64()?);
        let fields = self.array(8)?;
        let allows = match (self.u64()?, fields) {
            (1, 1) => Allows::SignGit,
            (2, 7) => Allows::Http(Http {
                // Too long is what a person may have typed, so it is found out later, as a bad rule.
                host: self.text(limits::SHORT_FIELD)?.into(),
                port: u16::try_from(self.u64()?).unwrap_or(0),
                methods: self.u64()?,
                path: self.text(limits::SHORT_FIELD)?.into(),
                auth: match (self.array(2)?, self.u64()?) {
                    (1, 1) => Auth::Bearer,
                    (1, 2) => Auth::Basic,
                    (2, 3) => Auth::Header(self.text(limits::SHORT_FIELD)?.into()),
                    _ => return Err(Code::BadRequest),
                },
                max_body: self.u64()?,
            }),
            _ => return Err(Code::BadRequest),
        };
        Ok((id, Rule { id: RuleId([0; 16]), name, per_hour, allows, until: None }))
    }
    /// `method, path and query, headers, body size`, as some program wrote them.
    pub fn wanted_request(&mut self) -> Outcome<WantedRequest<'a>> {
        let (method, target) = (self.text(MESSAGE_MAX)?, self.text(MESSAGE_MAX)?);
        let headers = (0..self.array(1024)?).map(|_| {
            self.tuple(2)?;
            Ok((self.text(MESSAGE_MAX)?, self.text(MESSAGE_MAX)?))
        });
        Ok(WantedRequest { method, target, headers: headers.collect::<Outcome<_>>()?, body: self.u64()? })
    }
    pub fn anything(&mut self) -> Outcome<&'a [u8]> {
        self.0.bytes(MESSAGE_MAX).map_err(bad)
    }
    /// COSE numbers, given without their minus sign.
    pub fn algorithms(&mut self) -> Outcome<Vec<i64>> {
        (0..self.array(CREDENTIALS)?).map(|_| i64::try_from(self.u64()?).map(|n| -n).map_err(|_| Code::BadRequest)).collect()
    }
    /// `user name, user handle, excluded, algorithms`, which follow the site.
    pub fn wish(&mut self, site: &'a str) -> Outcome<Wish<'a>> {
        let user_name = self.text(limits::SHORT_FIELD)?;
        let user_handle = self.0.bytes(limits::USER_HANDLE).map_err(bad)?;
        Ok(Wish { site, user_name, user_handle, excluded: self.credentials()?, algorithms: self.algorithms()? })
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

/// `[rule name, item title]`, or `[]`: for the record of what was used.
pub(crate) fn used(w: &mut Writer, by: Option<(&Rule, &str)>) {
    w.array(by.map_or(0, |_| 2));
    if let Some((rule, title)) = by {
        w.text(&rule.name).text(title);
    }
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
        5 => Ok(ItemKind::Card),
        6 => Ok(ItemKind::Address),
        _ => Err(Code::BadRequest),
    }
}

/// `[id, revision, kind, title, username, sites, has secret, has notes, has code, fields, passkeys, rules,
/// SSH public key?]` each.
/// Kind 0 is a damaged item. It must not keep the owner from all the others. One that a later version wrote
/// is not damaged: it could be deleted by mistake, so nothing is listed then.
pub(crate) fn list(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Reply> {
    let mut all = Vec::new();
    for id in vault.items(s)? {
        match vault.look(s, id) {
            Err(VaultError::IntegrityFailure | VaultError::ResourceLimit) => all.push((id, vault.revision(s, id)?, None)),
            other => match other? {
                (revision, Stored::Item(p)) if !p.kind.is_hidden() => all.push((id, revision, Some(p))),
                _ => {}
            },
        }
    }
    let mut w = Writer::with_capacity(16 + all.len() * 512);
    w.array(all.len());
    for (id, revision, p) in all {
        let Some(p) = p else {
            w.array(13).bytes(&id.0).bytes(&revision.0).u64(0).text("").text("").array(0);
            w.u64(0).u64(0).u64(0).array(0).array(0).array(0).array(0);
            continue;
        };
        w.array(13).bytes(&id.0).bytes(&revision.0).u64(p.kind as u64).text(&p.title).text(&p.username).array(p.urls.len());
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
        w.array(p.rules.len());
        for x in &p.rules {
            w.array(5).bytes(&x.id.0).text(&x.name).u64(x.per_hour);
            match &x.allows {
                Allows::SignGit => _ = w.array(1).u64(1),
                Allows::Http(h) => {
                    w.array(7).u64(2).text(&h.host).u64(h.port.into()).u64(h.methods).text(&h.path);
                    h.auth.write(&mut w);
                    w.u64(h.max_body);
                }
            }
            w.array(x.until.iter().len());
            if let Some(t) = x.until {
                w.u64(t);
            }
        }
        let key = signing::signer(&p);
        w.array(key.iter().len());
        if let Some(k) = &key {
            w.text(&k.line());
        }
    }
    Ok(w.finish())
}

/// What a browser asks for.
#[derive(Clone, Copy)]
pub(crate) enum Wanted {
    Password,
    Code,
    Card,
    Address,
}

impl Wanted {
    pub fn is_in(self, p: &ItemPayload) -> bool {
        !p.shelf.is_away()
            && match self {
                Self::Password => p.kind == ItemKind::Login && !p.secret.is_empty(),
                Self::Code => p.kind == ItemKind::Login && p.totp.is_some(),
                Self::Card => p.kind == ItemKind::Card && !p.secret.is_empty(),
                Self::Address => p.kind == ItemKind::Address,
            }
    }
    /// The saved address that lets the item be used at this page. A card or an address belongs to no site, so it
    /// may go to any page, and it is empty: the owner has to be shown where it goes.
    pub fn fits(self, p: &ItemPayload, page: &Origin) -> Option<String> {
        match self {
            _ if !self.is_in(p) => None,
            Self::Password | Self::Code => fitting(&p.urls, page, true).map(|o| o.to_string()),
            Self::Card | Self::Address => Some(String::new()),
        }
    }
}

/// Shows every item that may be used, one after the other: not one that cannot be read, nor one that the owner
/// has put into the archive or the trash.
pub(crate) fn each_item(vault: &Vault<Store, Checkpoints>, s: &Session, mut show: impl FnMut(ItemId, RevisionId, ItemPayload)) -> Outcome<()> {
    each_stored(vault, s, |id, revision, p| {
        if !p.shelf.is_away() {
            show(id, revision, p);
        }
    })
}

/// Also those in the archive and the trash.
pub(crate) fn each_stored(vault: &Vault<Store, Checkpoints>, s: &Session, mut show: impl FnMut(ItemId, RevisionId, ItemPayload)) -> Outcome<()> {
    each_of_all(vault, s, |id, revision, p| {
        if !p.kind.is_hidden() {
            show(id, revision, p);
        }
    })
}

/// The passwords that `KeepMade` holds, with their times, the latest first.
pub(crate) fn made(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Vec<(ItemId, RevisionId, u64, ItemPayload)>> {
    let mut all = Vec::new();
    each_of_all(vault, s, |id, revision, p| {
        if p.kind == ItemKind::Made {
            all.push((id, revision, p.shelf.created, p));
        }
    })?;
    all.sort_by_key(|m| (std::cmp::Reverse(m.2), m.0));
    Ok(all)
}

/// The times of a new item. One that the same request made already keeps them, so that the request still says the same.
pub(crate) fn stamp(vault: &Vault<Store, Checkpoints>, s: &Session, item: ItemId, p: &mut ItemPayload) -> Outcome<()> {
    let created = match vault.read(s, item) {
        Ok((_, there)) => there.shelf.created,
        Err(VaultError::NotFound) => unix_time(),
        Err(e) => return Err(e.into()),
    };
    (p.shelf.created, p.shelf.changed) = (created, created);
    Ok(())
}

/// What an item said before a change.
pub(crate) struct Before {
    secret: Zeroizing<String>,
    username: Zeroizing<String>,
    notes: Zeroizing<String>,
    fields: Vec<Field>,
}

impl Before {
    pub fn of(p: &ItemPayload) -> Self {
        let field = |f: &Field| Field { name: f.name.clone(), value: f.value.clone(), hidden: f.hidden };
        Self {
            secret: Zeroizing::new(p.secret.clone()),
            username: Zeroizing::new(p.username.clone()),
            notes: Zeroizing::new(p.notes.clone()),
            fields: p.fields.iter().map(field).collect(),
        }
    }

    /// Puts what is gone on the shelf. A field that only has another name or place is not gone.
    pub fn keep(&self, p: &mut ItemPayload, now: u64) {
        if p.secret != *self.secret {
            p.shelf.remember(&self.secret, now);
        }
        for f in self.fields.iter().rev().filter(|f| !p.fields.iter().any(|new| new.value == f.value)).collect::<Vec<_>>() {
            p.shelf.keep(Was::Field, &f.name, &f.value, f.hidden, now);
        }
        if p.notes != *self.notes {
            p.shelf.keep(Was::Notes, "", &self.notes, false, now);
        }
        if p.username != *self.username {
            p.shelf.keep(Was::Username, "", &self.username, false, now);
        }
    }
}

/// Everything but the pieces of files.
pub(crate) fn each_of_all(vault: &Vault<Store, Checkpoints>, s: &Session, mut show: impl FnMut(ItemId, RevisionId, ItemPayload)) -> Outcome<()> {
    for id in vault.items(s)? {
        match vault.look(s, id) {
            Err(VaultError::IntegrityFailure | VaultError::ResourceLimit) => {}
            other => {
                if let (revision, Stored::Item(p)) = other? {
                    show(id, revision, p);
                }
            }
        }
    }
    Ok(())
}

/// The items for one page.
pub(crate) fn usable(vault: &Vault<Store, Checkpoints>, s: &Session, wanted: Wanted, page: &Origin) -> Outcome<Reply> {
    let mut found = Vec::new();
    each_item(vault, s, |id, revision, p| {
        if let Some(saved) = wanted.fits(&p, page) {
            found.push((id, revision, p, saved));
        }
    })?;
    reply(found.len(), found.len() * 512, |w| {
        for (id, revision, p, saved) in &found {
            w.array(5).bytes(&id.0).bytes(&revision.0).text(&p.title).text(&p.username).text(saved);
        }
    })
}

/// The one field that a reference names. Another item of the same name makes it unclear, and that is as good
/// as none.
pub(crate) fn locate(vault: &Vault<Store, Checkpoints>, s: &Session, reference: &str, not: &[ItemId]) -> Outcome<Reply> {
    let (title, field) = reference::read(reference).ok_or(Code::NotFound)?;
    let mut found = Vec::new();
    each_item(vault, s, |id, revision, p| {
        if p.title == title && !not.contains(&id) {
            found.push((id, revision, reference::part(&p, field)));
        }
    })?;
    let [(id, revision, Some(part))] = found[..] else { return Err(Code::NotFound) };
    let (part, index) = match part {
        Part::Secret => (1, 0),
        Part::Notes => (2, 0),
        Part::Field(i) => (3, i as u64),
        Part::Code => (4, 0),
        Part::Username => (5, 0),
    };
    reply(4, 64, |w| _ = w.bytes(&id.0).bytes(&revision.0).u64(part).u64(index))
}

/// More than any site lists.
const CREDENTIALS: usize = 1024;

/// What a site asks a new passkey to be.
pub(crate) struct Wish<'a> {
    site: &'a str,
    user_name: &'a str,
    user_handle: &'a [u8],
    excluded: Vec<Vec<u8>>,
    algorithms: Vec<i64>,
}

impl Wish<'_> {
    pub fn asked(&self) -> Registration<'_> {
        Registration {
            rp_id: self.site,
            user_name: self.user_name,
            user_handle: self.user_handle,
            excluded: &self.excluded,
            algorithms: &self.algorithms,
        }
    }
}

/// Whether this one may answer. A site that lists none leaves the choice to the owner.
pub(crate) fn may_sign(k: &Passkey, site: &str, allowed: &[Vec<u8>]) -> bool {
    k.rp_id == site && (allowed.is_empty() || allowed.contains(&k.credential_id))
}

/// Passkeys for one site.
pub(crate) fn passkeys(vault: &Vault<Store, Checkpoints>, s: &Session, site: &str, allowed: &[Vec<u8>]) -> Outcome<Reply> {
    let mut found = Vec::new();
    each_item(vault, s, |id, revision, p| {
        for k in p.passkeys.iter().filter(|k| may_sign(k, site, allowed)) {
            found.push((id, revision, p.title.clone(), k.user_name.clone(), k.credential_id.clone(), k.user_handle.clone()));
        }
    })?;
    reply(found.len(), found.len() * 512, |w| {
        for (id, revision, title, user, credential, handle) in &found {
            w.array(6).bytes(&id.0).bytes(&revision.0).text(title).text(user).bytes(credential).bytes(handle);
        }
    })
}

/// What would become of a wish now.
pub(crate) enum Plan {
    New,
    /// An earlier answer may never have reached the site: the same account, a moment ago, never used since.
    /// It is given out again, or the owner would be left with two that look the same and one of them dead.
    Again(ItemId, RevisionId, ItemPayload, usize),
    /// The site does not want a second one beside it.
    Excluded(ItemId, RevisionId, ItemPayload),
}

/// The passkeys made just now and never used. An older one is never given out again: its site may have
/// revoked it because the key leaked, or may still have it and refuse to take it twice. In memory only, so
/// after a restart there is a second passkey at worst.
#[derive(Default)]
pub(crate) struct Fresh(HashMap<Vec<u8>, u64>);

impl Fresh {
    const SECONDS: u64 = 5 * 60;

    pub fn made(&mut self, credential: &[u8], now: u64) {
        self.0.retain(|_, t| now.saturating_sub(*t) < Self::SECONDS);
        self.0.insert(credential.into(), now);
    }
    pub fn forget(&mut self, credential: &[u8]) {
        self.0.remove(credential);
    }
    fn has(&self, credential: &[u8], now: u64) -> bool {
        self.0.get(credential).is_some_and(|t| now.saturating_sub(*t) < Self::SECONDS)
    }
}

pub(crate) fn plan(vault: &Vault<Store, Checkpoints>, s: &Session, asked: &Registration<'_>, fresh: &Fresh, now: u64) -> Outcome<Plan> {
    let mut plan = Plan::New;
    let same = |k: &Passkey| {
        k.rp_id == asked.rp_id && k.user_handle == asked.user_handle && k.user_name == asked.user_name && fresh.has(&k.credential_id, now)
    };
    each_stored(vault, s, |id, revision, p| {
        if matches!(plan, Plan::Excluded(..)) || p.shelf.trashed.is_some() {
            // As good as deleted, so it is no reason to refuse a new one.
        } else if p.passkeys.iter().any(|k| is_excluded(asked, k)) {
            plan = Plan::Excluded(id, revision, p);
        } else if let Some(at) = p.passkeys.iter().position(same).filter(|_| !p.shelf.archived) {
            // One in the archive signs nothing, so the site must not be told of it as the new one.
            plan = Plan::Again(id, revision, p, at);
        }
    })?;
    Ok(plan)
}

/// What the item of a new passkey is called: like its site. If the same account has one already, a number
/// follows, larger than those there are, because nothing else would tell which of them is the later one.
pub(crate) fn passkey_title(vault: &Vault<Store, Checkpoints>, s: &Session, asked: &Registration<'_>) -> Outcome<String> {
    let mut last = 0u32;
    each_stored(vault, s, |_, _, p| {
        if p.passkeys.iter().any(|k| k.rp_id == asked.rp_id && k.user_name == asked.user_name) {
            let number = p.title.strip_prefix(asked.rp_id).and_then(|rest| rest.strip_prefix(' ')?.parse().ok());
            last = last.max(number.unwrap_or(1));
        }
    })?;
    Ok(if last == 0 { asked.rp_id.into() } else { format!("{} {}", asked.rp_id, last.saturating_add(1)) })
}

/// See `Op::Shelves`.
pub(crate) fn shelves(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Reply> {
    let mut found = Vec::new();
    each_stored(vault, s, |id, _, p| {
        if p.shelf != Shelf::default() {
            found.push((id, p.shelf.clone()));
        }
    })?;
    reply(found.len(), found.len() * 512, |w| {
        for (id, s) in &found {
            w.array(10).bytes(&id.0).u64(s.favorite.into()).u64(s.archived.into()).array(s.tags.len());
            for t in &s.tags {
                w.text(t);
            }
            w.array(s.earlier.len());
            for e in &s.earlier {
                w.u64(e.until);
            }
            w.array(s.trashed.iter().len());
            if let Some(t) = s.trashed {
                w.u64(t);
            }
            w.text(&s.place).u64(s.created).u64(s.changed).array(s.replaced.len());
            for x in &s.replaced {
                w.array(4).u64(x.part as u64).text(&x.name).u64(x.hidden.into()).u64(x.until);
            }
        }
    })
}

/// See `Op::Review`. Nothing of a secret leaves, only which ones are alike.
pub(crate) fn review(vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Reply> {
    let mut groups: HashMap<[u8; 32], Vec<usize>> = HashMap::new();
    let mut all = Vec::new();
    each_item(vault, s, |id, _, p| {
        if p.kind == ItemKind::Login && !p.secret.is_empty() {
            groups.entry(vault_crypto::intent_digest(p.secret.as_bytes())).or_default().push(all.len());
            all.push((id, !password::is_strong(&p.secret, &[&p.username, &p.title]), 0, health::could_have_code(&p)));
        }
    })?;
    let mut same: Vec<_> = groups.into_values().filter(|g| g.len() > 1).collect();
    same.sort();
    for (n, group) in same.iter().enumerate() {
        for at in group {
            all[*at].2 = n as u64 + 1;
        }
    }
    all.retain(|(_, weak, group, code)| *weak || *group > 0 || *code);
    reply(all.len(), all.len() * 32, |w| {
        for (id, weak, group, code) in &all {
            w.array(4).bytes(&id.0).u64((*weak).into()).u64(*group).u64((*code).into());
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
