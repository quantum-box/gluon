//! CSV as Chrome, Apple's Passwords, Bitwarden, 1Password and Firefox write it. Which one it was does not
//! matter: each column is known by its name, and what an unknown one holds becomes an extra field.

use super::{Import, ImportError, Left, NO_NAME, push};
use vault_crypto::parse_totp;
use vault_format::{ItemKind, ItemPayload, Site};
use zeroize::Zeroizing;

#[derive(Clone, Copy, PartialEq)]
enum Column {
    Title,
    Site,
    /// Several in one cell, with a comma between them.
    Sites,
    Username,
    Password,
    Notes,
    Code,
    Favorite,
    Archived,
    Tag,
    /// Several in one cell, with this between them.
    Tags(char),
    /// `name: value`, one to a line.
    Fields,
    Kind,
    /// About the other program only, such as when it last used the password.
    Useless,
    Unknown,
}

fn column(name: &str) -> Column {
    match name.trim().to_ascii_lowercase().as_str() {
        "name" | "title" => Column::Title,
        "url" => Column::Site,
        "login_uri" => Column::Sites,
        "username" | "login_username" => Column::Username,
        "password" | "login_password" => Column::Password,
        "note" | "notes" => Column::Notes,
        "otpauth" | "login_totp" => Column::Code,
        "favorite" => Column::Favorite,
        "archived" | "archiveddate" => Column::Archived,
        "folder" => Column::Tag,
        "tags" => Column::Tags(';'),
        "collections" => Column::Tags(','),
        "fields" => Column::Fields,
        "type" => Column::Kind,
        "reprompt" | "httprealm" | "formactionorigin" | "guid" | "timecreated" | "timelastused" | "timepasswordchanged" => Column::Useless,
        _ => Column::Unknown,
    }
}

type Row = Vec<Zeroizing<String>>;

pub(super) fn read(data: &[u8]) -> Result<Import, ImportError> {
    let mut rest = data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data);
    let names = row(&mut rest).ok_or(ImportError::NotAnExport)?;
    let columns: Vec<_> = names.iter().map(|n| column(n)).collect();
    let has = |wanted: &[Column]| columns.iter().any(|c| wanted.contains(c));
    // Of two columns with the same meaning, nobody could tell which one counts.
    let twice = columns.iter().enumerate().any(|(i, c)| !matches!(c, Column::Useless | Column::Unknown) && columns[..i].contains(c));
    if twice || !has(&[Column::Site, Column::Sites]) || !has(&[Column::Username]) || !has(&[Column::Password]) {
        return Err(ImportError::NotAnExport);
    }
    let mut out = Import::default();
    let mut number = 1;
    while !rest.is_empty() {
        number += 1;
        let kept = match row(&mut rest) {
            Some(cells) if cells.iter().all(|c| c.is_empty()) => true,
            Some(cells) if cells.len() == columns.len() => out.row(&names, &columns, cells),
            _ => {
                out.leave(Left::UnreadableItem, 1);
                false
            }
        };
        if !kept {
            out.rows.push(number);
        }
    }
    Ok(out)
}

/// Takes one row off the front. None if it cannot be read: then the next one starts on the next line, so
/// that a single stray quote does not swallow the rest of the file.
fn row(rest: &mut &[u8]) -> Option<Row> {
    let start = *rest;
    let line = start.iter().position(|b| *b == b'\n').map_or(start.len(), |n| n + 1);
    *rest = &start[line..];
    let (mut cells, mut at, mut readable) = (Row::new(), 0, true);
    loop {
        let (cell, end) = if start.get(at) == Some(&b'"') { quoted(start, at + 1)? } else { plain(start, at) };
        match String::from_utf8(cell) {
            Ok(text) => cells.push(text.into()),
            Err(e) => {
                drop(Zeroizing::new(e.into_bytes()));
                readable = false;
            }
        }
        at = match &start[end..] {
            [b',', ..] => end + 1,
            [] | [b'\r'] => break *rest = &[],
            [b'\n', next @ ..] | [b'\r', b'\n', next @ ..] => break *rest = next,
            _ => return None,
        };
    }
    readable.then_some(cells)
}

/// The cell, and where it ends.
fn plain(data: &[u8], from: usize) -> (Vec<u8>, usize) {
    let mut end = data[from..].iter().position(|b| matches!(b, b',' | b'\n')).map_or(data.len(), |n| from + n);
    if end > from && data[end - 1] == b'\r' && data.get(end) != Some(&b',') {
        end -= 1;
    }
    (data[from..end].to_vec(), end)
}

/// A quote inside is written twice. None if there is no last one.
fn quoted(data: &[u8], from: usize) -> Option<(Vec<u8>, usize)> {
    let mut end = from;
    loop {
        end += data[end..].iter().position(|b| *b == b'"')?;
        if data.get(end + 1) != Some(&b'"') {
            break;
        }
        end += 2;
    }
    // Sized up front: a growing buffer would leave unwiped copies behind.
    let mut cell = Vec::with_capacity(end - from);
    let mut at = from;
    while at < end {
        cell.push(data[at]);
        at += if data[at] == b'"' { 2 } else { 1 };
    }
    Some((cell, end + 1))
}

impl Import {
    /// Whether it could be kept.
    fn row(&mut self, names: &Row, columns: &[Column], cells: Row) -> bool {
        let mut p = ItemPayload::new(ItemKind::Login, "");
        for ((name, column), mut cell) in names.iter().zip(columns).zip(cells) {
            if cell.is_empty() {
                continue;
            }
            let yes = !matches!(&cell[..], "0" | "false" | "FALSE");
            match column {
                Column::Title => p.title = std::mem::take(&mut *cell),
                Column::Site => site(&mut p, &cell),
                Column::Sites => sites(&cell).for_each(|s| site(&mut p, s)),
                Column::Username => p.username = std::mem::take(&mut *cell),
                Column::Password => p.secret = std::mem::take(&mut *cell),
                Column::Notes => p.notes = std::mem::take(&mut *cell),
                Column::Code => {
                    p.totp = parse_totp(&cell);
                    if p.totp.is_none() {
                        self.leave(Left::CodeAsField, 1);
                        push(&mut p, name, std::mem::take(&mut *cell), true);
                    }
                }
                Column::Favorite => p.shelf.favorite = yes,
                Column::Archived => p.shelf.archived = yes,
                Column::Tag => self.tag(&mut p, &cell),
                Column::Tags(between) => cell.split(*between).for_each(|t| self.tag(&mut p, t)),
                Column::Fields => fields(&mut p, &cell),
                Column::Kind if *cell == "note" => p.kind = ItemKind::Note,
                Column::Kind | Column::Useless => {}
                // It could be a secret.
                Column::Unknown => push(&mut p, name, std::mem::take(&mut *cell), true),
            }
        }
        if p.title.trim().is_empty() {
            let host = p.urls.first().map(|u| host(&u.url)).filter(|h| !h.is_empty());
            p.title = host.or(Some(&p.username[..]).filter(|u| !u.is_empty())).unwrap_or(NO_NAME).into();
        }
        self.keep(p)
    }
}

fn host(url: &str) -> &str {
    let rest = url.split_once("://").map_or(url, |(_, r)| r);
    let rest = rest.split(['/', '?', '#']).next().unwrap_or_default();
    rest.rsplit_once('@').map_or(rest, |(_, h)| h)
}

fn site(p: &mut ItemPayload, url: &str) {
    let url = url.trim();
    // Some programs let the owner leave out the scheme. Without one it would never match a page.
    let bare = !url.contains("://") && host(url).contains('.') && host(url).chars().all(|c| c.is_alphanumeric() || "-.:".contains(c));
    let url = if bare { format!("https://{url}") } else { url.into() };
    if !url.is_empty() && !p.urls.iter().any(|u| u.url == url) {
        p.urls.push(Site::exact(&url));
    }
}

/// A comma may also belong to an address. It ends one if a scheme follows, or if there was no path yet.
fn sites(cell: &str) -> impl Iterator<Item = &str> {
    let mut rest = Some(cell);
    std::iter::from_fn(move || {
        let all = rest?;
        let ends = |at: usize| {
            let next = all[at + 1..].split(',').next().unwrap_or_default();
            next.contains("://") || !all[..at].split_once("://").map_or(&all[..at], |(_, r)| r).contains(['/', '?', '#'])
        };
        let end = all.match_indices(',').map(|(at, _)| at).find(|at| ends(*at));
        rest = end.map(|at| &all[at + 1..]);
        Some(&all[..end.unwrap_or(all.len())])
    })
}

/// The file does not say which of them were hidden, so all of them are.
fn fields(p: &mut ItemPayload, cell: &str) {
    let mut found: Vec<(&str, Zeroizing<String>)> = Vec::new();
    for line in cell.split('\n') {
        match (line.split_once(": "), found.last_mut()) {
            (Some((name, value)), _) => found.push((name, value.to_owned().into())),
            // The value before it has several lines.
            (None, Some((_, value))) => *value = format!("{}\n{line}", **value).into(),
            (None, None) => found.push(("", line.to_owned().into())),
        }
    }
    for (name, mut value) in found {
        push(p, name, std::mem::take(&mut *value), true);
    }
}
