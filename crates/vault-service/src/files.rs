//! Files that belong to an item. Each is kept in pieces, in items of their own that the owner never sees as such.

use crate::{Checkpoints, Code, Outcome, unix_time};
use std::collections::BTreeSet;
use std::io::{Read, Write};
use std::path::Path;
use std::sync::Arc;
use vault_format::{ItemKind, ItemPayload, Piece};
use vault_protocol::{Filed, Session, Stored, Vault};
use vault_store::Store;
use vault_types::*;
use zeroize::Zeroizing;

/// Everything that a file is, for the list.
pub(crate) struct Kept {
    pub file: [u8; 16],
    pub name: Zeroizing<String>,
    /// So far, in bytes.
    pub size: u64,
    /// Not while other devices are still sending it.
    pub whole: bool,
}

type Pieces = Vec<(ItemId, RevisionId, Arc<Filed>)>;

fn pieces(vault: &Vault<Store, Checkpoints>, s: &Session, wanted: impl Fn(&Filed) -> bool) -> Outcome<Pieces> {
    let mut all = Vec::new();
    for id in vault.items(s)? {
        match vault.look(s, id) {
            Ok((revision, Stored::Piece(p))) if wanted(&p) => all.push((id, revision, p)),
            Ok(_) | Err(VaultError::IntegrityFailure | VaultError::ResourceLimit) => {}
            Err(e) => return Err(e.into()),
        }
    }
    // A piece that is there twice, as after two devices brought in the same backup, counts once.
    all.sort_by_key(|(id, _, p)| (p.file, p.index, *id));
    Ok(all)
}

/// One file, if it belongs to the item.
fn theirs(vault: &Vault<Store, Checkpoints>, s: &Session, item: ItemId, file: [u8; 16]) -> Outcome<Pieces> {
    let binder = vault.read(s, item)?.1.shelf.binder.ok_or(Code::NotFound)?;
    pieces(vault, s, |p| p.file == file && p.binder == Some(binder))
}

/// The files of an item, by their names.
pub(crate) fn of(vault: &Vault<Store, Checkpoints>, s: &Session, item: ItemId) -> Outcome<Vec<Kept>> {
    let Some(binder) = vault.read(s, item)?.1.shelf.binder else { return Ok(vec![]) };
    let mut all = pieces(vault, s, |p| p.binder == Some(binder))?;
    all.dedup_by_key(|(_, _, p)| (p.file, p.index));
    let one = |p: &[(ItemId, RevisionId, Arc<Filed>)]| Kept {
        file: p[0].2.file,
        name: p[0].2.name.clone(),
        size: p.iter().map(|(_, _, p)| p.size).sum(),
        whole: p.len() as u64 == p[0].2.total,
    };
    let mut files: Vec<_> = all.chunk_by(|a, b| a.2.file == b.2.file).map(one).collect();
    files.sort_by(|a, b| (&*a.name, a.file).cmp(&(&*b.name, b.file)));
    Ok(files)
}

/// The items that keep a file. The pieces of files are themselves never in the archive nor the trash.
pub(crate) fn cut(binder: [u8; 16], file: [u8; 16], name: &str, data: &[u8]) -> Outcome<Vec<ItemPayload>> {
    if data.len() > limits::FILE || name.is_empty() {
        return Err(if name.is_empty() { Code::BadRequest } else { Code::ResourceLimit });
    }
    let parts: Vec<_> = if data.is_empty() { vec![data] } else { data.chunks(limits::FILE_PIECE).collect() };
    let (total, now) = (parts.len() as u64, unix_time());
    let piece = |(index, part): (usize, &&[u8])| {
        let mut p = ItemPayload::new(ItemKind::File, name);
        p.piece = Some(Piece { file, index: index as u64, total, data: part.to_vec() });
        (p.shelf.binder, p.shelf.created) = (Some(binder), now);
        p
    };
    Ok(parts.iter().enumerate().map(piece).collect())
}

fn contents(path: &Path) -> Outcome<Zeroizing<Vec<u8>>> {
    let file = std::fs::File::open(path).map_err(|_| Code::Storage)?;
    // Sized up front: a growing buffer would leave unwiped copies behind.
    let mut data = Zeroizing::new(Vec::with_capacity(limits::FILE + 1));
    file.take(limits::FILE as u64 + 1).read_to_end(&mut data).map_err(|_| Code::Storage)?;
    if data.len() > limits::FILE { Err(Code::ResourceLimit) } else { Ok(data) }
}

/// Puts a file to an item, all in one step. `file` names it, so the same request again changes nothing.
pub(crate) fn add(vault: &mut Vault<Store, Checkpoints>, s: &Session, file: [u8; 16], item: ItemId, base: RevisionId, name: &str, path: &Path) -> Outcome<(RevisionId, bool)> {
    let there = pieces(vault, s, |_| true)?;
    let (current, mut p) = vault.read(s, item)?;
    if there.iter().any(|(_, _, p)| p.file == file) {
        return Ok((current, vault.bring(s, &[])?));
    }
    if current != base {
        return Err(Code::RevisionConflict);
    }
    if p.kind.is_hidden() {
        return Err(Code::NotFound);
    }
    let data = contents(path)?;
    if there.iter().map(|(_, _, p)| p.size).sum::<u64>() + data.len() as u64 > limits::FILES {
        return Err(Code::ResourceLimit);
    }
    // The name of the item, so that two devices that each add the first file agree.
    let binder = p.shelf.binder.unwrap_or(item.0);
    let mut changes = Vec::new();
    if p.shelf.binder.is_none() {
        (p.shelf.binder, p.shelf.changed) = (Some(binder), unix_time());
        p.make_room();
        changes.push((item, Some(base), Some(p)));
    }
    for piece in cut(binder, file, name, &data)? {
        changes.push((ItemId(vault_crypto::random(&vault_crypto::OsEntropy)?), None, Some(piece)));
    }
    let anchored = vault.bring(s, &changes)?;
    Ok((vault.revision(s, item)?, anchored))
}

/// Writes a whole file to `path`, where nothing may be yet.
pub(crate) fn save(vault: &Vault<Store, Checkpoints>, s: &Session, item: ItemId, file: [u8; 16], path: &Path) -> Outcome<()> {
    let mut all = theirs(vault, s, item, file)?;
    all.dedup_by_key(|(_, _, p)| p.index);
    let total = all.first().ok_or(Code::NotFound)?.2.total;
    if all.len() as u64 != total || !all.iter().zip(0..).all(|((_, _, p), n)| (p.index, p.total) == (n, total)) {
        return Err(Code::NotFound);
    }
    let mut new = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut new, 0o600);
    let mut out = new.write(true).create_new(true).open(path).map_err(|_| Code::Storage)?;
    for (id, _, _) in &all {
        let p = vault.read(s, *id)?.1;
        out.write_all(&p.piece.as_ref().ok_or(Code::IntegrityFailure)?.data).map_err(|_| Code::Storage)?;
    }
    Ok(())
}

pub(crate) fn remove(vault: &mut Vault<Store, Checkpoints>, s: &Session, item: ItemId, file: [u8; 16]) -> Outcome<bool> {
    let all = theirs(vault, s, item, file)?;
    Ok(vault.bring(s, &all.iter().map(|(id, revision, _)| (*id, Some(*revision), None)).collect::<Vec<_>>())?)
}

/// Before these items go for good: removes their files, except those that another item has too, as after both versions
/// of an item were kept. If this stops in between, the items are still there, and asking again finishes it.
pub(crate) fn leave(vault: &mut Vault<Store, Checkpoints>, s: &Session, going: &BTreeSet<ItemId>) -> Outcome<()> {
    let (mut theirs, mut others) = (BTreeSet::new(), BTreeSet::new());
    for id in vault.items(s)? {
        match vault.look(s, id) {
            Ok((_, Stored::Item(p))) if going.contains(&id) => theirs.extend(p.shelf.binder),
            Ok((_, Stored::Item(p))) => others.extend(p.shelf.binder),
            Ok(_) | Err(VaultError::IntegrityFailure | VaultError::ResourceLimit) => {}
            Err(e) => return Err(e.into()),
        }
    }
    theirs.retain(|b| !others.contains(b));
    if theirs.is_empty() {
        return Ok(());
    }
    let all = pieces(vault, s, |p| p.binder.is_some_and(|b| theirs.contains(&b)))?;
    vault.bring(s, &all.iter().map(|(id, revision, _)| (*id, Some(*revision), None)).collect::<Vec<_>>())?;
    Ok(())
}
