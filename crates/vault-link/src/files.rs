//! Two files: the messages as they came from the server, and a sealed record of everything else.
//!
//! The record names how many messages count. They are added first and forced to disk, and only then does a new
//! record take the place of the old one. Whatever lies behind the last message that counts is from a moment
//! before a crash, and is written over.

use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, ErrorKind, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use vault_sync::limits::MESSAGE;
use vault_types::{Result, VaultError};

fn io(_: std::io::Error) -> VaultError {
    VaultError::Storage
}

pub struct Files {
    folder: PathBuf,
    /// Where the next message goes.
    end: u64,
}

impl Files {
    pub fn new(folder: &Path) -> Self {
        Self { folder: folder.into(), end: 0 }
    }

    fn messages(&self) -> PathBuf {
        self.folder.join("messages")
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

    /// Gives one message after the other, from the first.
    pub fn reader(&mut self) -> Result<impl FnMut() -> Option<Vec<u8>>> {
        let mut file = BufReader::new(File::open(self.messages()).map_err(io)?);
        self.end = 0;
        Ok(move || {
            let mut size = [0; 4];
            file.read_exact(&mut size).ok()?;
            let size = u32::from_be_bytes(size) as usize;
            if size > MESSAGE {
                return None;
            }
            let mut message = vec![0; size];
            file.read_exact(&mut message).ok()?;
            self.end += 4 + size as u64;
            Some(message)
        })
    }

    pub fn save(&mut self, fresh: &[Vec<u8>], record: &[u8]) -> Result<()> {
        if !fresh.is_empty() || self.end == 0 {
            let mut f = OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(self.messages()).map_err(io)?;
            f.set_len(self.end).map_err(io)?;
            f.seek(SeekFrom::Start(self.end)).map_err(io)?;
            for m in fresh {
                f.write_all(&(m.len() as u32).to_be_bytes()).map_err(io)?;
                f.write_all(m).map_err(io)?;
                self.end += 4 + m.len() as u64;
            }
            f.sync_all().map_err(io)?;
        }
        replace(&self.record(), record)
    }

    /// The record goes first: without it the messages mean nothing.
    pub fn remove(&self) -> Result<()> {
        for path in [self.record(), self.folder.join("record-new"), self.messages(), self.folder.join("spare"), self.folder.join("spare-new")] {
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
