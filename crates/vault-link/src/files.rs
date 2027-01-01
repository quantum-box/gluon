//! Two files: the messages as they came from the server, and a sealed record of everything else.
//!
//! The record names how many messages count. They are added first and forced to disk, and only then does a new
//! record take the place of the old one. Whatever lies behind the last message that counts is from a moment
//! before a crash, and is written over.
//!
//! When old messages are let go of, those that are left go to a file of another name, with their places. The
//! record that names it takes the place of the old one only after that, so there is always one that fits.

use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, ErrorKind, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use vault_sync::{Placed, limits::MESSAGE};
use vault_types::{Result, VaultError};

fn io(_: std::io::Error) -> VaultError {
    VaultError::Storage
}

pub struct Files {
    folder: PathBuf,
    /// Where the next message goes.
    end: u64,
    /// Which set of messages. The first has no places in it, as they are all there.
    base: u64,
    /// The place of the next message.
    count: u64,
}

impl Files {
    pub fn new(folder: &Path) -> Self {
        Self { folder: folder.into(), end: 0, base: 0, count: 0 }
    }

    fn messages(&self) -> PathBuf {
        self.named(self.base)
    }
    fn named(&self, base: u64) -> PathBuf {
        self.folder.join(if base == 0 { "messages".into() } else { format!("messages-{base}") })
    }
    fn record(&self) -> PathBuf {
        self.folder.join("record")
    }

    /// `None` only if certain that there is none.
    pub fn read_record(&self) -> Result<Option<Vec<u8>>> {
        match fs::read(self.record()) {
            Ok(b) => Ok(Some(b)),
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
            Err(e) => Err(io(e)),
        }
    }

    /// Gives one message after the other, from the first. `base` is what the record says. What was given last is
    /// the last one that counts.
    pub fn reader(&mut self, base: u64) -> Result<impl FnMut() -> Option<Placed>> {
        self.base = base;
        let mut file = BufReader::new(File::open(self.messages()).map_err(io)?);
        (self.end, self.count) = (0, 0);
        Ok(move || {
            let mut number = || {
                let mut n = [0; 4];
                file.read_exact(&mut n).ok()?;
                Some(u32::from_be_bytes(n))
            };
            let place = if base == 0 { self.count } else { number()?.into() };
            let size = number()? as usize;
            if size > MESSAGE {
                return None;
            }
            let mut message = vec![0; size];
            file.read_exact(&mut message).ok()?;
            self.end += if base == 0 { 4 } else { 8 } + size as u64;
            self.count = place + 1;
            Some((place, message))
        })
    }

    /// As `reader`, without changing where the next one goes.
    pub fn read_again(&self) -> Result<impl FnMut() -> Option<Placed>> {
        let mut same = Self { folder: self.folder.clone(), end: 0, base: 0, count: 0 };
        let end = self.count;
        let mut all = Vec::new();
        {
            let mut next = same.reader(self.base)?;
            while let Some(m) = next().filter(|(place, _)| *place < end) {
                all.push(m);
            }
        }
        let mut all = all.into_iter();
        Ok(move || all.next())
    }

    /// In place of all messages that were there. The record that is saved next must be the one for `base`.
    pub fn restart(&mut self, base: u64, messages: &[Placed]) -> Result<()> {
        (self.base, self.end, self.count) = (base, 0, 0);
        let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(self.messages()).map_err(io)?;
        for (place, m) in messages {
            self.write(&mut f, *place, m)?;
        }
        f.sync_all().map_err(io)?;
        sync(&self.folder)
    }

    fn write(&mut self, f: &mut File, place: u64, m: &[u8]) -> Result<()> {
        if self.base > 0 {
            f.write_all(&u32::try_from(place).map_err(|_| VaultError::ResourceLimit)?.to_be_bytes()).map_err(io)?;
            self.end += 4;
        }
        f.write_all(&(m.len() as u32).to_be_bytes()).map_err(io)?;
        f.write_all(m).map_err(io)?;
        self.end += 4 + m.len() as u64;
        self.count = place + 1;
        Ok(())
    }

    /// Once a record is saved that belongs to another set.
    pub fn remove_others(&self) -> Result<()> {
        for path in self.sets()? {
            if path != self.messages() {
                fs::remove_file(path).map_err(io)?;
            }
        }
        Ok(())
    }

    fn sets(&self) -> Result<Vec<PathBuf>> {
        let all = match fs::read_dir(&self.folder) {
            Ok(all) => all.collect::<std::io::Result<Vec<_>>>().map_err(io)?,
            Err(e) if e.kind() == ErrorKind::NotFound => vec![],
            Err(e) => return Err(io(e)),
        };
        let set = |name: &std::ffi::OsString| name.to_str().is_some_and(|n| n == "messages" || n.starts_with("messages-"));
        Ok(all.into_iter().filter(|e| set(&e.file_name())).map(|e| e.path()).collect())
    }

    pub fn save(&mut self, fresh: &[Vec<u8>], record: &[u8]) -> Result<()> {
        if !fresh.is_empty() || self.end == 0 {
            let mut f = OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(self.messages()).map_err(io)?;
            f.set_len(self.end).map_err(io)?;
            f.seek(SeekFrom::Start(self.end)).map_err(io)?;
            for m in fresh {
                self.write(&mut f, self.count, m)?;
            }
            f.sync_all().map_err(io)?;
        }
        replace(&self.record(), record)
    }

    /// The record goes first: without it the messages mean nothing.
    pub fn remove(&self) -> Result<()> {
        let first = [self.record(), self.folder.join("record-new")];
        for path in first.into_iter().chain(self.sets()?).chain([self.folder.join("spare"), self.folder.join("spare-new")]) {
            match fs::remove_file(path) {
                Err(e) if e.kind() != ErrorKind::NotFound => return Err(io(e)),
                _ => {}
            }
        }
        if self.folder.exists() { self.sync_folder() } else { Ok(()) }
    }

    fn sync_folder(&self) -> Result<()> {
        sync(&self.folder)
    }
}

fn sync(folder: &Path) -> Result<()> {
    File::open(folder).and_then(|d| d.sync_all()).map_err(io)
}

/// Either the old one or the new one is there, whatever happens. The other name is this one with `-new`.
pub fn replace(path: &Path, bytes: &[u8]) -> Result<()> {
    let (folder, mut name) = (path.parent().ok_or(VaultError::Storage)?, path.as_os_str().to_owned());
    name.push("-new");
    let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&name).map_err(io)?;
    f.write_all(bytes).map_err(io)?;
    f.sync_all().map_err(io)?;
    fs::rename(&name, path).map_err(io)?;
    sync(folder)
}
