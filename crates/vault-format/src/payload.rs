//! Plaintext structures. They exist only encrypted at rest and never implement Debug.

use crate::cbor::{Reader, Writer};
use std::collections::BTreeMap;
use vault_types::*;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum ItemKind {
    Login = 1,
    Note = 2,
    ApiToken = 3,
    SshKey = 4,
    /// A payment card. The number is the secret, and the name on it the user name. Since schema 4, like the next one.
    Card = 5,
    /// A person's name, address and telephone number. The full name is the user name.
    Address = 6,
    /// One piece of a file that belongs to the items with the same `Shelf::binder`. Since schema 5, like the next one.
    File = 7,
    /// A password that was made and may have been lost before it was saved. The site is the title.
    Made = 8,
    /// What the owner calls one of the vaults that the items are sorted into (docs/adr/0017-vaults.md). The name is the
    /// title, and the user name is what `Shelf::place` says of the items in it. Since schema 6.
    Vault = 9,
}

impl ItemKind {
    /// Kept for another item or for a while, and not an item that the owner would see in the list.
    pub fn is_hidden(self) -> bool {
        matches!(self, Self::File | Self::Made | Self::Vault)
    }
}

/// What the fields of a card or an address are called. The names are stored, so they never change. Those that
/// HTML has a word for in `autocomplete` are called the same. Any other field is one of the owner's own.
pub mod part {
    /// Month and year as the owner typed them, or `2030-12`.
    pub const EXPIRY: &str = "cc-exp";
    pub const SECURITY_CODE: &str = "cc-csc";
    pub const KANA: &str = "name-kana";
    /// Only where the full name does not tell them apart, as after an import.
    pub const GIVEN_NAME: &str = "given-name";
    pub const FAMILY_NAME: &str = "family-name";
    pub const ORGANIZATION: &str = "organization";
    pub const POSTAL_CODE: &str = "postal-code";
    pub const REGION: &str = "address-level1";
    pub const CITY: &str = "address-level2";
    pub const LINE_1: &str = "address-line1";
    pub const LINE_2: &str = "address-line2";
    pub const COUNTRY: &str = "country";
    pub const TELEPHONE: &str = "tel";
    pub const EMAIL: &str = "email";
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum TotpHash {
    Sha1 = 1,
    Sha256 = 2,
    Sha512 = 3,
}

#[derive(Zeroize, ZeroizeOnDrop)]
pub struct Totp {
    /// Raw bytes, already decoded from base32.
    pub seed: Vec<u8>,
    #[zeroize(skip)]
    pub hash: TotpHash,
    pub digits: u64,
    pub period: u64,
}

impl Totp {
    pub fn new(seed: Vec<u8>) -> Self {
        Self { seed, hash: TotpHash::Sha1, digits: 6, period: 30 }
    }

    fn is_valid(&self) -> bool {
        (1..=limits::SHORT_FIELD).contains(&self.seed.len()) && (6..=8).contains(&self.digits) && (1..=3600).contains(&self.period)
    }
}

/// Where an item may be filled.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Site {
    pub url: String,
    /// Also on other hosts of the same registrable domain. Off unless the owner asks for it.
    pub whole_site: bool,
}

impl Site {
    pub fn exact(url: &str) -> Self {
        Self { url: url.into(), whole_site: false }
    }
}

/// Anything the fixed fields have no place for. Named so that `op://vault/item/field` can find it.
#[derive(Zeroize, ZeroizeOnDrop)]
pub struct Field {
    pub name: String,
    pub value: String,
    /// Whether to hide it on screen. It is encrypted either way.
    pub hidden: bool,
}

/// A WebAuthn credential using ES256, the only algorithm so far.
#[derive(Zeroize, ZeroizeOnDrop)]
pub struct Passkey {
    /// The site it belongs to. Must match exactly before it may sign.
    pub rp_id: String,
    pub credential_id: Vec<u8>,
    pub user_handle: Vec<u8>,
    pub user_name: String,
    /// P-256 private scalar. Whether it is in range is checked where it is used.
    pub private_key: [u8; 32],
}

impl Passkey {
    const ES256: u64 = 1;

    fn is_valid(&self) -> bool {
        (1..=limits::SHORT_FIELD).contains(&self.rp_id.len())
            && (16..=limits::CREDENTIAL_ID).contains(&self.credential_id.len())
            && (1..=limits::USER_HANDLE).contains(&self.user_handle.len())
            && self.user_name.len() <= limits::SHORT_FIELD
    }
}

/// Permission to use an item without asking the owner each time. It is kept inside the item: whoever can
/// only write to the disk cannot add one, and it is gone when the item is.
#[derive(Clone, PartialEq, Eq, Zeroize)]
pub struct Rule {
    #[zeroize(skip)]
    pub id: RuleId,
    pub name: String,
    pub per_hour: u64,
    #[zeroize(skip)]
    pub allows: Allows,
    /// When it ends, in Unix seconds. Since schema 3: those from before have no end.
    pub until: Option<u64>,
}

/// Each kind of use has a number and its own limits. Nothing is allowed that is not named here.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Allows {
    /// Signatures for git by the SSH key in the item. What is signed holds only a hash, so there is no
    /// limit to set on the repository, the program, or commits as opposed to tags.
    SignGit,
    /// Requests that carry the item's secret. Whoever asks for one never gets to see it.
    Http(Http),
}

/// Where a secret may be sent, and how. Only the sizes are checked here: `vault-use` alone knows what the
/// parts mean, and looks at them again before each use.
#[derive(Clone, PartialEq, Eq, Debug)]
pub struct Http {
    pub host: String,
    pub port: u16,
    /// One bit for each of `METHODS`.
    pub methods: u64,
    /// One path, or all that begin with it if it ends with `/*`.
    pub path: String,
    pub auth: Auth,
    /// In bytes.
    pub max_body: u64,
}

/// How the server wants to be shown the secret.
#[derive(Clone, PartialEq, Eq, Debug)]
pub enum Auth {
    /// `Authorization: Bearer <secret>`
    Bearer,
    /// `Authorization: Basic <user name and secret>`
    Basic,
    /// The secret alone, in a header of this name.
    Header(String),
}

impl Http {
    /// The order is stored: another one would let a rule do what the owner never allowed. New ones go last.
    pub const METHODS: [&str; 6] = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"];

    fn is_valid(&self) -> bool {
        let sized = |s: &str, max| (1..=max).contains(&s.len());
        sized(&self.host, limits::HTTP_HOST)
            && self.port > 0
            && (1..1 << Self::METHODS.len()).contains(&self.methods)
            && sized(&self.path, limits::HTTP_PATH)
            && !matches!(&self.auth, Auth::Header(name) if !sized(name, limits::HTTP_HEADER_NAME))
            && self.max_body <= limits::HTTP_BODY
    }
}

impl Rule {
    pub fn is_valid(&self) -> bool {
        self.allows.is_valid()
            && (1..=limits::RULE_NAME).contains(&self.name.chars().count())
            && !self.name.trim().is_empty()
            && !self.name.contains(char::is_control)
            && (1..=limits::RULE_PER_HOUR).contains(&self.per_hour)
    }
}

impl Allows {
    const SIGN_GIT: u64 = 1;
    const HTTP: u64 = 2;

    fn is_valid(&self) -> bool {
        match self {
            Self::SignGit => true,
            Self::Http(h) => h.is_valid(),
        }
    }

    fn room(&self) -> usize {
        match self {
            Self::SignGit => 0,
            Self::Http(h) => h.host.len() + h.path.len() + if let Auth::Header(name) = &h.auth { name.len() } else { 0 } + 48,
        }
    }

    /// `{0: number of the kind, then its limits}`
    fn write(&self, w: &mut Writer) {
        match self {
            Self::SignGit => _ = w.map(1).f(0).u64(Self::SIGN_GIT),
            Self::Http(h) => {
                w.map(7).f(0).u64(Self::HTTP).f(1).text(&h.host).f(2).u64(h.port.into()).f(3).u64(h.methods);
                w.f(4).text(&h.path).f(5);
                h.auth.write(w);
                w.f(6).u64(h.max_body);
            }
        }
    }

    fn read(r: &mut Reader<'_>) -> Result<Self> {
        let fields = r.map_len(8)?;
        match (r.f(0)?.u64()?, fields) {
            (Self::SIGN_GIT, 1) => Ok(Self::SignGit),
            (Self::HTTP, 7) => Ok(Self::Http(Http {
                host: r.f(1)?.text(limits::HTTP_HOST)?.into(),
                port: u16::try_from(r.f(2)?.u64()?).map_err(|_| VaultError::IntegrityFailure)?,
                methods: r.f(3)?.u64()?,
                path: r.f(4)?.text(limits::HTTP_PATH)?.into(),
                auth: Auth::read(r.f(5)?)?,
                max_body: r.f(6)?.u64()?,
            })),
            _ => Err(VaultError::UnsupportedFormat),
        }
    }
}

/// `[1]`, `[2]` or `[3, name]`, stored and in messages alike.
impl Auth {
    pub fn write(&self, w: &mut Writer) {
        match self {
            Self::Bearer => _ = w.array(1).u64(1),
            Self::Basic => _ = w.array(1).u64(2),
            Self::Header(name) => _ = w.array(2).u64(3).text(name),
        }
    }

    pub fn read(r: &mut Reader<'_>) -> Result<Self> {
        let parts = r.array(2)?;
        match (r.u64()?, parts) {
            (1, 1) => Ok(Self::Bearer),
            (2, 1) => Ok(Self::Basic),
            (3, 2) => Ok(Self::Header(r.text(limits::HTTP_HEADER_NAME)?.into())),
            _ => Err(VaultError::UnsupportedFormat),
        }
    }
}

/// A secret that was replaced, for the site that never took the new one.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Earlier {
    pub secret: String,
    /// When it was replaced, in Unix seconds.
    pub until: u64,
}

/// Which part of an item another one took the place of.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum Part {
    Username = 1,
    Notes = 2,
    /// The field of this name.
    Field = 3,
}

/// What was in the item before, other than its secret.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Replaced {
    #[zeroize(skip)]
    pub part: Part,
    /// Only for a field.
    pub name: String,
    pub value: String,
    /// Whether it was hidden on screen.
    pub hidden: bool,
    /// When it was replaced, in Unix seconds.
    pub until: u64,
}

/// How the owner keeps the item, and what was in it before. Nobody whom it is shared with gets any of this.
#[derive(Clone, Default, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Shelf {
    pub favorite: bool,
    /// Out of the way: not filled in, and no program may use it.
    pub archived: bool,
    pub tags: Vec<String>,
    /// The latest first.
    pub earlier: Vec<Earlier>,
    /// When it was put in the trash, in Unix seconds. As far out of the way as an archived one. Since schema 5,
    /// like everything below.
    pub trashed: Option<u64>,
    /// The vault it is in, as `ItemKind::Vault` says, or nothing for the one that everybody has. Before schema 6
    /// this was the name itself, so one that no item of that kind speaks of is called what stands here.
    pub place: String,
    /// In Unix seconds, or 0 where nobody knows.
    pub created: u64,
    pub changed: u64,
    /// The latest first.
    pub replaced: Vec<Replaced>,
    /// Found again in the files that belong to the item.
    pub binder: Option<[u8; 16]>,
}

impl Shelf {
    pub fn is_valid(&self) -> bool {
        let tag = |t: &String| (1..=limits::TAG_NAME).contains(&t.chars().count()) && t.trim() == t && !t.contains(char::is_control);
        let was = |x: &Replaced| !x.value.is_empty() && x.name.len() <= limits::SHORT_FIELD && (x.part == Part::Field || x.name.is_empty());
        self.tags.len() <= limits::TAGS
            && self.tags.iter().all(tag)
            && self.tags.iter().enumerate().all(|(i, t)| !self.tags[..i].contains(t))
            && self.earlier.len() <= limits::EARLIER
            && self.earlier.iter().all(|e| !e.secret.is_empty())
            && (self.place.is_empty() || tag(&self.place))
            && self.replaced.len() <= limits::REPLACED
            && self.replaced.iter().all(was)
    }

    /// Whether programs, browsers and searches are to pass it by.
    pub fn is_away(&self) -> bool {
        self.archived || self.trashed.is_some()
    }

    /// What only schema 5 has a place for.
    fn needs_5(&self) -> bool {
        self.trashed.is_some() || !self.place.is_empty() || self.created != 0 || self.changed != 0 || !self.replaced.is_empty() || self.binder.is_some()
    }

    /// What is about to go, unless there was nothing.
    pub fn keep(&mut self, part: Part, name: &str, value: &str, hidden: bool, until: u64) {
        if value.is_empty() {
            return;
        }
        self.replaced.retain(|x| (x.part, &*x.name, &*x.value) != (part, name, value));
        self.replaced.insert(0, Replaced { part, name: name.into(), value: value.into(), hidden, until });
        self.replaced.truncate(limits::REPLACED);
    }

    /// The secret that is about to go, unless there was none.
    pub fn remember(&mut self, secret: &str, until: u64) {
        if secret.is_empty() {
            return;
        }
        self.earlier.retain(|e| e.secret != secret);
        self.earlier.insert(0, Earlier { secret: secret.into(), until });
        self.earlier.truncate(limits::EARLIER);
    }
}

/// One piece of a file, in an item of its own: a whole file in one item would not fit, and would be sent again
/// with every change to its item.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Piece {
    /// The same for all pieces of one file.
    pub file: [u8; 16],
    /// From 0.
    pub index: u64,
    pub total: u64,
    pub data: Vec<u8>,
}

impl Piece {
    fn is_valid(&self) -> bool {
        (1..=limits::FILE_PIECES as u64).contains(&self.total) && self.index < self.total && self.data.len() <= limits::FILE_PIECE
    }
}

#[derive(Zeroize, ZeroizeOnDrop)]
pub struct ItemPayload {
    #[zeroize(skip)]
    pub kind: ItemKind,
    pub title: String,
    pub username: String,
    pub secret: String,
    pub totp: Option<Totp>,
    pub urls: Vec<Site>,
    pub notes: String,
    pub fields: Vec<Field>,
    pub passkeys: Vec<Passkey>,
    pub rules: Vec<Rule>,
    /// Since schema 2.
    pub shelf: Shelf,
    /// There if and only if the kind is `File`. Since schema 5.
    pub piece: Option<Piece>,
    /// Stands in for the first field that a later version adds.
    #[cfg(feature = "rehearsal")]
    pub later: String,
}

impl ItemPayload {
    /// The value of the first field with this name, if it is not empty.
    pub fn field(&self, name: &str) -> Option<&str> {
        self.fields.iter().find(|f| f.name == name).map(|f| &*f.value).filter(|v| !v.is_empty())
    }

    pub fn new(kind: ItemKind, title: &str) -> Self {
        Self {
            kind,
            title: title.into(),
            username: String::new(),
            secret: String::new(),
            urls: Vec::new(),
            notes: String::new(),
            totp: None,
            fields: Vec::new(),
            passkeys: Vec::new(),
            rules: Vec::new(),
            shelf: Shelf::default(),
            piece: None,
            #[cfg(feature = "rehearsal")]
            later: String::new(),
        }
    }

    /// The lowest number that has a place for all of this. An item that uses nothing new stays readable by
    /// older programs.
    pub fn schema(&self) -> u64 {
        #[cfg(feature = "rehearsal")]
        if !self.later.is_empty() {
            return format::SCHEMA + 1;
        }
        if self.kind == ItemKind::Vault {
            6
        } else if self.kind.is_hidden() || self.piece.is_some() || self.shelf.needs_5() {
            5
        } else if matches!(self.kind, ItemKind::Card | ItemKind::Address) {
            4
        } else if self.rules.iter().any(|x| x.until.is_some()) {
            3
        } else if self.shelf != Shelf::default() {
            2
        } else {
            format::FIRST_SCHEMA
        }
    }

    /// How many fields an item has. 3 only added one to a rule, and 4 and 6 only kinds. 5 added two.
    fn fields(schema: u64) -> u64 {
        10 + u64::from(schema >= 2) + 2 * u64::from(schema >= 5) + u64::from(schema > format::SCHEMA)
    }

    /// At least as many bytes as it takes when encoded.
    fn size(&self) -> usize {
        // What fitted before schema 5 still has to.
        128 * if self.schema() >= 5 { 2 } else { 1 }
            + [&self.title, &self.username, &self.secret, &self.notes].iter().map(|s| s.len()).sum::<usize>()
            + self.totp.iter().map(|t| t.seed.len() + 32).sum::<usize>()
            + self.urls.iter().map(|u| u.url.len() + 8).sum::<usize>()
            + self.fields.iter().map(|f| f.name.len() + f.value.len() + 32).sum::<usize>()
            + self.passkeys.iter().map(|k| k.rp_id.len() + k.credential_id.len() + k.user_handle.len() + k.user_name.len() + 96).sum::<usize>()
            + self.rules.iter().map(|x| x.name.len() + 48 + 10 * x.until.iter().len() + x.allows.room()).sum::<usize>()
            + self.shelf.tags.iter().map(|t| t.len() + 8).sum::<usize>()
            + self.shelf.earlier.iter().map(|e| e.secret.len() + 24).sum::<usize>()
            + self.shelf.place.len()
            + self.shelf.replaced.iter().map(|x| x.name.len() + x.value.len() + 40).sum::<usize>()
            + self.piece.iter().map(|x| x.data.len() + 64).sum::<usize>()
    }

    /// Forgets the oldest of what was replaced until the rest fits: it must never be in the way of a change.
    pub fn make_room(&mut self) {
        while self.size() > limits::ITEM_PLAIN && self.shelf.replaced.pop().is_some() {}
    }

    pub fn encode(&self) -> Result<Zeroizing<Vec<u8>>> {
        let short = |s: &str| s.len() <= limits::SHORT_FIELD;
        // Sized up front: a growing buffer would leave unwiped copies behind.
        let size = self.size();
        if !short(&self.title)
            || !short(&self.username)
            || !self.totp.iter().all(Totp::is_valid)
            || self.urls.len() > limits::URLS
            || !self.urls.iter().all(|u| short(&u.url))
            || self.fields.len() > limits::FIELDS
            || !self.fields.iter().all(|f| short(&f.name))
            || self.passkeys.len() > limits::PASSKEYS
            || !self.passkeys.iter().all(Passkey::is_valid)
            || self.rules.len() > limits::RULES
            || !self.rules.iter().all(Rule::is_valid)
            || !self.shelf.is_valid()
            || (self.kind == ItemKind::File) != self.piece.is_some()
            || !self.piece.iter().all(Piece::is_valid)
            || size > limits::ITEM_PLAIN
        {
            return Err(VaultError::ResourceLimit);
        }
        let mut w = Writer::with_capacity(size);
        w.map(Self::fields(self.schema())).f(0).u64(self.kind as u64).f(1).text(&self.title).f(2).text(&self.username);
        w.f(3).text(&self.secret).f(4).array(self.totp.iter().len());
        if let Some(t) = &self.totp {
            w.map(4).f(0).bytes(&t.seed).f(1).u64(t.hash as u64).f(2).u64(t.digits).f(3).u64(t.period);
        }
        w.f(5).array(self.urls.len());
        for u in &self.urls {
            w.map(2).f(0).text(&u.url).f(1).u64(u.whole_site.into());
        }
        w.f(6).text(&self.notes).f(7).array(self.fields.len());
        for x in &self.fields {
            w.map(3).f(0).text(&x.name).f(1).text(&x.value).f(2).u64(x.hidden.into());
        }
        w.f(8).array(self.passkeys.len());
        for k in &self.passkeys {
            w.map(6).f(0).u64(Passkey::ES256).f(1).text(&k.rp_id).f(2).bytes(&k.credential_id);
            w.f(3).bytes(&k.user_handle).f(4).text(&k.user_name).f(5).bytes(&k.private_key);
        }
        w.f(9).array(self.rules.len());
        for x in &self.rules {
            w.map(4 + x.until.iter().len() as u64).f(0).bytes(&x.id.0).f(1).text(&x.name).f(2).u64(x.per_hour).f(3);
            x.allows.write(&mut w);
            if let Some(t) = x.until {
                w.f(4).u64(t);
            }
        }
        if self.schema() >= 2 {
            let s = &self.shelf;
            w.f(10).map(4).f(0).u64(s.favorite.into()).f(1).u64(s.archived.into()).f(2).array(s.tags.len());
            for t in &s.tags {
                w.text(t);
            }
            w.f(3).array(s.earlier.len());
            for e in &s.earlier {
                w.map(2).f(0).text(&e.secret).f(1).u64(e.until);
            }
        }
        if self.schema() >= 5 {
            let s = &self.shelf;
            w.f(11).map(6).f(0).array(s.trashed.iter().len());
            if let Some(t) = s.trashed {
                w.u64(t);
            }
            w.f(1).text(&s.place).f(2).u64(s.created).f(3).u64(s.changed).f(4).array(s.replaced.len());
            for x in &s.replaced {
                w.map(5).f(0).u64(x.part as u64).f(1).text(&x.name).f(2).text(&x.value).f(3).u64(x.hidden.into()).f(4).u64(x.until);
            }
            w.f(5).array(s.binder.iter().len());
            if let Some(b) = &s.binder {
                w.bytes(b);
            }
            w.f(12).array(self.piece.iter().len());
            if let Some(x) = &self.piece {
                w.map(4).f(0).bytes(&x.file).f(1).u64(x.index).f(2).u64(x.total).f(3).bytes(&x.data);
            }
        }
        #[cfg(feature = "rehearsal")]
        if !self.later.is_empty() {
            w.f(13).text(&self.later);
        }
        Ok(w.finish())
    }

    /// `schema` is the number in the envelope around it.
    pub fn decode(schema: u64, bytes: &[u8]) -> Result<Self> {
        let mut r = Reader::new(bytes, limits::ITEM_PLAIN)?;
        r.map(Self::fields(schema))?;
        let kind = match r.f(0)?.u64()? {
            1 => ItemKind::Login,
            2 => ItemKind::Note,
            3 => ItemKind::ApiToken,
            4 => ItemKind::SshKey,
            5 if schema >= 4 => ItemKind::Card,
            6 if schema >= 4 => ItemKind::Address,
            7 if schema >= 5 => ItemKind::File,
            8 if schema >= 5 => ItemKind::Made,
            9 if schema >= 6 => ItemKind::Vault,
            _ => return Err(VaultError::UnsupportedFormat),
        };
        let mut p = Self::new(kind, r.f(1)?.text(limits::SHORT_FIELD)?);
        p.username = r.f(2)?.text(limits::SHORT_FIELD)?.into();
        p.secret = r.f(3)?.text(limits::ITEM_PLAIN)?.into();
        if r.f(4)?.array(1)? == 1 {
            r.map(4)?;
            let mut t = Totp::new(r.f(0)?.bytes(limits::SHORT_FIELD)?.into());
            t.hash = match r.f(1)?.u64()? {
                1 => TotpHash::Sha1,
                2 => TotpHash::Sha256,
                3 => TotpHash::Sha512,
                _ => return Err(VaultError::UnsupportedFormat),
            };
            (t.digits, t.period) = (r.f(2)?.u64()?, r.f(3)?.u64()?);
            if !t.is_valid() {
                return Err(VaultError::IntegrityFailure);
            }
            p.totp = Some(t);
        }
        for _ in 0..r.f(5)?.array(limits::URLS)? {
            r.map(2)?;
            p.urls.push(Site { url: r.f(0)?.text(limits::SHORT_FIELD)?.into(), whole_site: flag(r.f(1)?.u64()?)? });
        }
        p.notes = r.f(6)?.text(limits::ITEM_PLAIN)?.into();
        for _ in 0..r.f(7)?.array(limits::FIELDS)? {
            r.map(3)?;
            let (name, value) = (r.f(0)?.text(limits::SHORT_FIELD)?.into(), r.f(1)?.text(limits::ITEM_PLAIN)?.into());
            let hidden = flag(r.f(2)?.u64()?)?;
            p.fields.push(Field { name, value, hidden });
        }
        // Reserved up front: growing would move private keys and leave unwiped copies.
        let count = r.f(8)?.array(limits::PASSKEYS)?;
        p.passkeys.reserve_exact(count);
        for _ in 0..count {
            r.map(6)?;
            if r.f(0)?.u64()? != Passkey::ES256 {
                return Err(VaultError::UnsupportedFormat);
            }
            let k = Passkey {
                rp_id: r.f(1)?.text(limits::SHORT_FIELD)?.into(),
                credential_id: r.f(2)?.bytes(limits::CREDENTIAL_ID)?.into(),
                user_handle: r.f(3)?.bytes(limits::USER_HANDLE)?.into(),
                user_name: r.f(4)?.text(limits::SHORT_FIELD)?.into(),
                private_key: r.f(5)?.fixed()?,
            };
            if !k.is_valid() {
                return Err(VaultError::IntegrityFailure);
            }
            p.passkeys.push(k);
        }
        for _ in 0..r.f(9)?.array(limits::RULES)? {
            let ends = match (r.map_len(5)?, schema) {
                (4, _) => false,
                (5, 3..) => true,
                _ => return Err(VaultError::IntegrityFailure),
            };
            let x = Rule {
                id: RuleId(r.f(0)?.fixed()?),
                name: r.f(1)?.text(limits::SHORT_FIELD)?.into(),
                per_hour: r.f(2)?.u64()?,
                allows: Allows::read(r.f(3)?)?,
                until: if ends { Some(r.f(4)?.u64()?) } else { None },
            };
            if !x.is_valid() {
                return Err(VaultError::IntegrityFailure);
            }
            p.rules.push(x);
        }
        if schema >= 2 {
            r.f(10)?.map(4)?;
            (p.shelf.favorite, p.shelf.archived) = (flag(r.f(0)?.u64()?)?, flag(r.f(1)?.u64()?)?);
            for _ in 0..r.f(2)?.array(limits::TAGS)? {
                p.shelf.tags.push(r.text(4 * limits::TAG_NAME)?.into());
            }
            let count = r.f(3)?.array(limits::EARLIER)?;
            p.shelf.earlier.reserve_exact(count);
            for _ in 0..count {
                r.map(2)?;
                p.shelf.earlier.push(Earlier { secret: r.f(0)?.text(limits::ITEM_PLAIN)?.into(), until: r.f(1)?.u64()? });
            }
        }
        if schema >= 5 {
            r.f(11)?.map(6)?;
            if r.f(0)?.array(1)? == 1 {
                p.shelf.trashed = Some(r.u64()?);
            }
            p.shelf.place = r.f(1)?.text(4 * limits::TAG_NAME)?.into();
            (p.shelf.created, p.shelf.changed) = (r.f(2)?.u64()?, r.f(3)?.u64()?);
            let count = r.f(4)?.array(limits::REPLACED)?;
            p.shelf.replaced.reserve_exact(count);
            for _ in 0..count {
                r.map(5)?;
                let part = match r.f(0)?.u64()? {
                    1 => Part::Username,
                    2 => Part::Notes,
                    3 => Part::Field,
                    _ => return Err(VaultError::UnsupportedFormat),
                };
                let (name, value) = (r.f(1)?.text(limits::SHORT_FIELD)?.into(), r.f(2)?.text(limits::ITEM_PLAIN)?.into());
                p.shelf.replaced.push(Replaced { part, name, value, hidden: flag(r.f(3)?.u64()?)?, until: r.f(4)?.u64()? });
            }
            if r.f(5)?.array(1)? == 1 {
                p.shelf.binder = Some(r.fixed()?);
            }
            if r.f(12)?.array(1)? == 1 {
                r.map(4)?;
                p.piece = Some(Piece { file: r.f(0)?.fixed()?, index: r.f(1)?.u64()?, total: r.f(2)?.u64()?, data: r.f(3)?.bytes(limits::FILE_PIECE)?.into() });
            }
        }
        if !p.shelf.is_valid() || (kind == ItemKind::File) != p.piece.is_some() || !p.piece.iter().all(Piece::is_valid) {
            return Err(VaultError::IntegrityFailure);
        }
        // Whatever needs less is written with a lower number.
        if schema <= format::SCHEMA && p.schema() != schema {
            return Err(VaultError::IntegrityFailure);
        }
        #[cfg(feature = "rehearsal")]
        if schema > format::SCHEMA {
            p.later = r.f(13)?.text(limits::ITEM_PLAIN)?.into();
        }
        r.end()?;
        Ok(p)
    }
}

fn flag(n: u64) -> Result<bool> {
    match n {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(VaultError::IntegrityFailure),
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
    /// The revision written, or for a deletion the one removed.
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
