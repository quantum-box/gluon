//! Reads what browsers and other password managers export: 1PUX of 1Password (a zip with JSON inside), or
//! CSV (see `csv`). Knows nothing of the vault.
//!
//! The file is plaintext from someone else's program, so this parser should run in a process that
//! holds no keys. Whatever has no place in an item is counted, never dropped in silence.

use serde_json::Value;
use std::collections::BTreeMap;
use std::io::{Read, Seek, SeekFrom};
use vault_crypto::parse_totp;
use vault_format::{Earlier, Field, ItemKind, ItemPayload, Site, part};
use vault_types::limits;
use zeroize::{Zeroize, Zeroizing};

mod csv;

const NO_NAME: &str = "（名前なし）";

/// Far beyond any real export; stops a tiny file that unpacks to fill the memory.
const DATA_MAX: u64 = 256 * 1024 * 1024;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ImportError {
    /// Neither a 1PUX file nor a CSV file with the columns that are needed, or damaged.
    NotAnExport,
    TooLarge,
}

/// Why something did not make it. Holds no titles or values, so it may be shown and logged.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
pub enum Left {
    /// A stored document or an attached file that is too large, one too many, or missing in the export.
    File,
    /// An earlier password, beyond the latest ones.
    OldPassword,
    /// A one-time code whose settings are not understood. Kept as a hidden extra field instead.
    CodeAsField,
    /// A second one-time code in the same item. Kept as a hidden extra field instead.
    ExtraCode,
    /// A field of a kind unknown to this version.
    UnknownField,
    /// A tag that is too long, or one too many.
    Tag,
    /// An item beyond the size limits, left out as a whole.
    ItemTooLarge,
    /// Something that is not an item at all.
    UnreadableItem,
}

#[derive(Default)]
pub struct Import {
    pub items: Vec<ItemPayload>,
    pub left: BTreeMap<Left, usize>,
    /// How many of the items were archived. They are included.
    pub archived: usize,
    /// Which rows of a CSV file were left out, as a spreadsheet counts them: the row of column names is 1.
    pub rows: Vec<usize>,
    pub files: Vec<Attached>,
}

/// A file that belongs to an item.
pub struct Attached {
    /// Its place in `Import::items`.
    pub item: usize,
    pub name: String,
    pub data: Zeroizing<Vec<u8>>,
}

/// Told apart by what is in the file, not by its name.
pub fn read(mut file: impl Read + Seek) -> Result<Import, ImportError> {
    let mut start = Vec::with_capacity(4);
    file.by_ref().take(4).read_to_end(&mut start).map_err(|_| ImportError::NotAnExport)?;
    let size = file.seek(SeekFrom::End(0)).map_err(|_| ImportError::NotAnExport)?;
    file.rewind().map_err(|_| ImportError::NotAnExport)?;
    let import = if start == b"PK\x03\x04" {
        read_1pux(file)?
    } else if size > DATA_MAX {
        return Err(ImportError::TooLarge);
    } else {
        let mut data = Zeroizing::new(Vec::with_capacity(size as usize + 1));
        file.take(DATA_MAX).read_to_end(&mut data).map_err(|_| ImportError::NotAnExport)?;
        csv::read(&data)?
    };
    // More than a vault can hold.
    if import.items.len() > limits::ITEMS { Err(ImportError::TooLarge) } else { Ok(import) }
}

fn read_1pux(file: impl Read + Seek) -> Result<Import, ImportError> {
    let mut zip = zip::ZipArchive::new(file).map_err(|_| ImportError::NotAnExport)?;
    let mut entry = zip.by_name("export.data").map_err(|_| ImportError::NotAnExport)?;
    let size = entry.size();
    if size > DATA_MAX {
        return Err(ImportError::TooLarge);
    }
    // The stated size is a claim; the limit below is what holds.
    let mut data = Zeroizing::new(Vec::with_capacity(size as usize + 1));
    entry.by_ref().take(DATA_MAX + 1).read_to_end(&mut data).map_err(|_| ImportError::NotAnExport)?;
    if data.len() as u64 > DATA_MAX {
        return Err(ImportError::TooLarge);
    }
    drop(entry);
    let (mut out, wanted) = read_data(&data)?;
    let mut room = limits::FILES;
    for Wanted { item, name, document } in wanted {
        match stored(&mut zip, &document, room) {
            Some(data) => {
                room -= data.len() as u64;
                out.files.push(Attached { item, name, data });
            }
            None => out.leave(Left::File, 1),
        }
    }
    Ok(out)
}

/// A file that an item names.
struct Wanted {
    item: usize,
    name: String,
    document: String,
}

impl Wanted {
    /// The name is cut where Gluon has no room for more.
    fn read(v: &Value) -> Option<(String, String)> {
        let (name, document) = (text(&v["fileName"]).trim(), text(&v["documentId"]));
        let name = if name.is_empty() { "file" } else { &name[..name.floor_char_boundary(limits::SHORT_FIELD)] };
        (!document.is_empty()).then(|| (name.into(), document.into()))
    }
}

/// 1Password calls it `files/DOCUMENT__NAME`.
fn stored(zip: &mut zip::ZipArchive<impl Read + Seek>, document: &str, room: u64) -> Option<Zeroizing<Vec<u8>>> {
    let start = format!("files/{document}__");
    let place = zip.file_names().position(|n| n.is_ok_and(|n| n.starts_with(&start)))?;
    let (entry, max) = (zip.by_index(place).ok()?, room.min(limits::FILE as u64));
    if entry.size() > max {
        return None;
    }
    let mut data = Zeroizing::new(Vec::with_capacity(entry.size() as usize + 1));
    entry.take(max + 1).read_to_end(&mut data).ok()?;
    (data.len() as u64 <= max).then_some(data)
}

fn read_data(json: &[u8]) -> Result<(Import, Vec<Wanted>), ImportError> {
    let mut root: Value = serde_json::from_slice(json).map_err(|_| ImportError::NotAnExport)?;
    let (mut out, mut wanted) = (Import::default(), Vec::new());
    let found = root["accounts"].as_array().ok_or(ImportError::NotAnExport).map(|accounts| {
        let several = accounts.iter().flat_map(|a| list(&a["vaults"])).count() > 1;
        for vault in accounts.iter().flat_map(|a| list(&a["vaults"])) {
            // The private one goes where everybody has one.
            let name = Some(&vault["attrs"]).filter(|a| several && text(&a["type"]) != "P").map_or("", |a| text(&a["name"]).trim());
            for item in list(&vault["items"]) {
                let (place, mut files) = (out.items.len(), Vec::new());
                out.item(item, &mut files);
                if out.items.len() > place {
                    let shelf = &mut out.items[place].shelf;
                    shelf.place = name.into();
                    if !shelf.is_valid() {
                        shelf.place.clear();
                    }
                    wanted.extend(files.into_iter().map(|(name, document)| Wanted { item: place, name, document }));
                } else {
                    out.leave(Left::File, files.len());
                }
            }
        }
    });
    wipe(&mut root);
    found.map(|()| (out, wanted))
}

fn list(v: &Value) -> impl Iterator<Item = &Value> {
    v.as_array().into_iter().flatten()
}

fn text(v: &Value) -> &str {
    v.as_str().unwrap_or_default()
}

fn wipe(v: &mut Value) {
    match v {
        Value::String(s) => s.zeroize(),
        Value::Array(a) => a.iter_mut().for_each(wipe),
        Value::Object(o) => o.values_mut().for_each(wipe),
        _ => {}
    }
}

impl Import {
    fn leave(&mut self, what: Left, n: usize) {
        if n > 0 {
            *self.left.entry(what).or_default() += n;
        }
    }

    /// `files` gets the name and the document of each that the item has.
    fn item(&mut self, v: &Value, files: &mut Vec<(String, String)>) {
        let (overview, details) = (&v["overview"], &v["details"]);
        if !overview.is_object() || !details.is_object() {
            return self.leave(Left::UnreadableItem, 1);
        }
        let kind = match text(&v["categoryUuid"]) {
            "001" | "005" => ItemKind::Login,
            "002" => ItemKind::Card,
            "004" => ItemKind::Address,
            "112" => ItemKind::ApiToken,
            "114" => ItemKind::SshKey,
            _ => ItemKind::Note,
        };
        let title = Some(text(&overview["title"])).filter(|t| !t.is_empty()).unwrap_or(NO_NAME);
        let mut p = ItemPayload::new(kind, title);
        p.notes = text(&details["notesPlain"]).into();
        p.secret = text(&details["password"]).into(); // where plain "Password" items keep it
        for url in list(&overview["urls"]).map(|u| text(&u["url"])).chain([text(&overview["url"])]) {
            if !url.is_empty() && !p.urls.iter().any(|u| u.url == url) {
                p.urls.push(Site::exact(url));
            }
        }
        for f in list(&details["loginFields"]) {
            let value = text(&f["value"]);
            match text(&f["designation"]) {
                "username" if p.username.is_empty() => p.username = value.into(),
                "password" if p.secret.is_empty() => p.secret = value.into(),
                _ if value.is_empty() => {}
                _ => {
                    let hidden = [&f["fieldType"], &f["type"]].iter().any(|t| text(t) == "P");
                    push(&mut p, text(&f["name"]), value.into(), hidden);
                }
            }
        }
        for section in list(&details["sections"]) {
            for f in list(&section["fields"]) {
                self.field(&mut p, text(&section["title"]), f);
            }
        }
        if p.kind == ItemKind::Address {
            name(&mut p);
        }
        let fields = list(&details["sections"]).flat_map(|s| list(&s["fields"])).map(|f| &f["value"]["file"]);
        for f in [&details["documentAttributes"], &v["file"]].into_iter().chain(fields).filter(|f| f.is_object()) {
            match Wanted::read(f) {
                // The same one can be named in two places.
                Some(f) if files.iter().any(|(_, document)| *document == f.1) => {}
                Some(f) => files.push(f),
                None => self.leave(Left::File, 1),
            }
        }
        p.shelf.favorite = v["favIndex"].as_i64().unwrap_or(0) > 0;
        p.shelf.archived = text(&v["state"]) == "archived";
        (p.shelf.created, p.shelf.changed) = (v["createdAt"].as_u64().unwrap_or(0), v["updatedAt"].as_u64().unwrap_or(0));
        for tag in list(&overview["tags"]) {
            self.tag(&mut p, text(tag));
        }
        let mut earlier: Vec<Earlier> = list(&details["passwordHistory"])
            .map(|e| Earlier { secret: text(&e["value"]).into(), until: e["time"].as_u64().unwrap_or(0) })
            .filter(|e| !e.secret.is_empty())
            .collect();
        earlier.sort_by_key(|e| std::cmp::Reverse(e.until));
        self.leave(Left::OldPassword, earlier.len().saturating_sub(limits::EARLIER));
        earlier.truncate(limits::EARLIER);
        p.shelf.earlier = earlier;
        self.keep(p);
    }

    fn tag(&mut self, p: &mut ItemPayload, tag: &str) {
        let tag = tag.trim();
        if tag.is_empty() || p.shelf.tags.iter().any(|t| t == tag) {
            return;
        }
        p.shelf.tags.push(tag.into());
        if !p.shelf.is_valid() {
            p.shelf.tags.pop();
            self.leave(Left::Tag, 1);
        }
    }

    /// Whether it could be kept.
    fn keep(&mut self, p: ItemPayload) -> bool {
        if p.encode().is_err() {
            self.leave(Left::ItemTooLarge, 1);
            return false;
        }
        self.archived += usize::from(p.shelf.archived);
        self.items.push(p);
        true
    }

    /// `value` is an object with one member, named after the kind of field.
    fn field(&mut self, p: &mut ItemPayload, section: &str, f: &Value) {
        let Some((kind, value)) = f["value"].as_object().and_then(|o| o.iter().next()) else {
            if !f["value"].is_null() {
                self.leave(Left::UnknownField, 1);
            }
            return;
        };
        let title = Some(text(&f["title"])).filter(|t| !t.is_empty()).unwrap_or(text(&f["id"]));
        let name = match (section, title) {
            ("", t) => t.to_string(),
            (s, t) => format!("{s} / {t}"),
        };
        if value.is_null() || value.as_str() == Some("") {
            return;
        }
        if place(p, text(&f["id"]), kind, value) {
            return;
        }
        let plain: Option<Zeroizing<String>> = match kind.as_str() {
            "concealed" | "string" | "url" | "phone" | "menu" | "gender" | "creditCardNumber" | "creditCardType" => value.as_str().map(|s| s.to_string().into()),
            "email" => value.as_str().or(value["email_address"].as_str()).map(|s| s.to_string().into()),
            "date" | "monthYear" => value.as_i64().map(|n| if kind == "date" { date(n) } else { month(n) }.into()),
            "address" => value.as_object().map(|o| {
                let parts = ["street", "city", "state", "zip", "country"].map(|k| o.get(k).map(text).unwrap_or_default());
                parts.into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(", ").into()
            }),
            "totp" => match value.as_str().map(|s| (s, parse_totp(s))) {
                Some((_, Some(t))) if p.totp.is_none() => {
                    p.totp = Some(t);
                    return;
                }
                Some((s, parsed)) => {
                    self.leave(if parsed.is_some() { Left::ExtraCode } else { Left::CodeAsField }, 1);
                    Some(s.to_string().into())
                }
                None => None,
            },
            "sshKey" => match value["privateKey"].as_str().filter(|_| p.secret.is_empty()) {
                Some(key) => {
                    p.secret = key.into();
                    return;
                }
                None => value["privateKey"].as_str().map(|s| s.to_string().into()),
            },
            "file" if value.is_object() => return, // `item` looks after it
            _ => None, // includes links between items, whose targets get new names here
        };
        let Some(mut plain) = plain else { return self.leave(Left::UnknownField, 1) };
        let hidden = matches!(kind.as_str(), "concealed" | "totp" | "sshKey" | "creditCardNumber");
        // Templates keep the main secret in a known field. Put it where every item has it.
        let main = matches!(text(&f["id"]), "credential" | "password") && kind == "concealed";
        if main && p.secret.is_empty() {
            p.secret = std::mem::take(&mut *plain);
        } else if text(&f["id"]) == "username" && p.username.is_empty() {
            p.username = std::mem::take(&mut *plain);
        } else {
            push(p, &name, std::mem::take(&mut *plain), hidden);
        }
    }
}

/// Puts what a card or an address always has where Gluon looks for it. Whether it did: only the first of a kind has
/// a place, and the rest is kept under the name that it had.
fn place(p: &mut ItemPayload, id: &str, kind: &str, value: &Value) -> bool {
    let plain = value.as_str().unwrap_or_default();
    let fields: Vec<(&str, String)> = match (p.kind, id, kind) {
        (ItemKind::Card, "ccnum", _) if p.secret.is_empty() && !plain.is_empty() => {
            p.secret = plain.into();
            return true;
        }
        (ItemKind::Card, "cardholder", _) if p.username.is_empty() && !plain.is_empty() => {
            p.username = plain.into();
            return true;
        }
        (ItemKind::Card, "cvv", _) => vec![(part::SECURITY_CODE, plain.into())],
        (ItemKind::Card, "expiry", _) => vec![(part::EXPIRY, value.as_i64().map(month).unwrap_or_default())],
        (ItemKind::Address, "firstname", _) => vec![(part::GIVEN_NAME, plain.into())],
        (ItemKind::Address, "lastname", _) => vec![(part::FAMILY_NAME, plain.into())],
        (ItemKind::Address, "company", _) => vec![(part::ORGANIZATION, plain.into())],
        (ItemKind::Address, _, "phone") => vec![(part::TELEPHONE, plain.into())],
        (ItemKind::Address, "email", _) => vec![(part::EMAIL, value.as_str().or(value["email_address"].as_str()).unwrap_or_default().into())],
        (ItemKind::Address, "address", "address") => {
            let mut lines = text(&value["street"]).lines().map(str::trim).filter(|l| !l.is_empty());
            let first = lines.next().unwrap_or_default().to_string();
            let rest = lines.collect::<Vec<_>>().join(" ");
            let of = |k: &str| text(&value[k]).to_string();
            vec![
                (part::POSTAL_CODE, of("zip")), (part::REGION, of("state")), (part::CITY, of("city")), (part::LINE_1, first), (part::LINE_2, rest),
                (part::COUNTRY, of("country")),
            ]
        }
        // Of a web site, and not the name of the person.
        (ItemKind::Address, "username", _) if !plain.is_empty() => {
            push(p, id, plain.into(), false);
            return true;
        }
        _ => return false,
    };
    let fields: Vec<_> = fields.into_iter().filter(|(_, v)| !v.is_empty()).collect();
    if fields.is_empty() || fields.iter().any(|(n, _)| p.field(n).is_some()) {
        return false;
    }
    for (name, value) in fields {
        push(p, name, value, name == part::SECURITY_CODE);
    }
    true
}

/// The full name from its two halves, in the order in which it is written. They stay beside it only if a page that
/// asks for them apart could not be given the same ones from the full name.
fn name(p: &mut ItemPayload) {
    let [given, family] = [part::GIVEN_NAME, part::FAMILY_NAME].map(|n| p.field(n).unwrap_or_default().to_string());
    let family_first = given.chars().chain(family.chars()).any(|c| c as u32 >= 0x2e80);
    p.username = if family_first { format!("{family} {given}") } else { format!("{given} {family}") }.trim().into();
    let is_clear = if family_first { !family.contains(char::is_whitespace) } else { !family.contains(char::is_whitespace) && !family.is_empty() };
    if is_clear && !given.is_empty() {
        p.fields.retain(|f| f.name != part::GIVEN_NAME && f.name != part::FAMILY_NAME);
    }
}

fn push(p: &mut ItemPayload, name: &str, value: String, hidden: bool) {
    // A label is not worth losing the item for.
    let mut end = name.len().min(limits::SHORT_FIELD);
    while !name.is_char_boundary(end) {
        end -= 1;
    }
    p.fields.push(Field { name: name[..end].into(), value, hidden });
}

/// Civil date from Unix seconds (Howard Hinnant's algorithm).
fn date(seconds: i64) -> String {
    let z = seconds.div_euclid(86_400) + 719_468;
    let era = z.div_euclid(146_097);
    let day_of_era = z.rem_euclid(146_097);
    let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let shifted = (5 * day_of_year + 2) / 153;
    let (day, month) = (day_of_year - (153 * shifted + 2) / 5 + 1, if shifted < 10 { shifted + 3 } else { shifted - 9 });
    format!("{:04}-{month:02}-{day:02}", year_of_era + era * 400 + i64::from(month <= 2))
}

/// 203012 means December 2030.
fn month(n: i64) -> String {
    if (1..=12).contains(&(n % 100)) { format!("{:04}-{:02}", n / 100, n % 100) } else { n.to_string() }
}

#[cfg(test)]
mod tests;
