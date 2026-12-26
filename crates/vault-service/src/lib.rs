//! The vault as numbered operations on bytes, for callers outside Rust.
//!
//! Messages are arrays with a fixed length, in the same strict encoding as the vault itself.
//! An optional value is an array of none or one. No reply names a key, and no error carries text.

mod password;
mod wire;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use vault_crypto::{Key, OsEntropy, RecoverySecret, parse_totp, random, totp_code};
use vault_format::cbor::{Reader, Writer};
use vault_format::{Field, Freshness, ItemKind, ItemPayload, Passkey, Site};
use vault_import::{Import, ImportError, read_1pux};
use vault_platform::{CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, NewRecovery, NewRotation, Report, Saved, Session, Status, Vault, create, restore, verify_backup};
use vault_store::{Store, create_folder};
use vault_types::*;
use wire::*;
use zeroize::Zeroizing;

pub type Reply = Zeroizing<Vec<u8>>;
type Outcome<T> = Result<T, Code>;

/// The largest message either way. An item can be up to 1 MiB.
pub const MESSAGE_MAX: usize = 2 * 1024 * 1024;

/// Part of the interface: numbers are never reused.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(i32)]
pub enum Code {
    BadRequest = 1,
    WeakPassword = 2,
    BadOneTimeCode = 3,
    NotAnExport = 4,
    UnlockFailed = 10,
    RecoveryNotConfigured = 11,
    CodeMistyped = 12,
    UnsupportedFormat = 13,
    IntegrityFailure = 14,
    RevisionConflict = 15,
    RollbackRejected = 16,
    AnchorMissing = 17,
    AnchorPending = 18,
    RotationInterrupted = 19,
    PasswordReused = 20,
    NotCommitted = 21,
    Indeterminate = 22,
    ResourceLimit = 23,
    SessionExpired = 24,
    RequestIdReused = 25,
    NotFound = 26,
    AlreadyExists = 27,
    Busy = 28,
    RandomUnavailable = 29,
    Storage = 30,
}

impl From<VaultError> for Code {
    fn from(e: VaultError) -> Self {
        match e {
            VaultError::UnlockFailed => Self::UnlockFailed,
            VaultError::RecoveryNotConfigured => Self::RecoveryNotConfigured,
            VaultError::CodeMistyped => Self::CodeMistyped,
            VaultError::UnsupportedFormat => Self::UnsupportedFormat,
            VaultError::IntegrityFailure => Self::IntegrityFailure,
            VaultError::RevisionConflict => Self::RevisionConflict,
            VaultError::RollbackRejected => Self::RollbackRejected,
            VaultError::AnchorMissing => Self::AnchorMissing,
            VaultError::AnchorPending => Self::AnchorPending,
            VaultError::RotationInterrupted => Self::RotationInterrupted,
            VaultError::PasswordReused => Self::PasswordReused,
            VaultError::NotCommitted => Self::NotCommitted,
            VaultError::Indeterminate => Self::Indeterminate,
            VaultError::ResourceLimit => Self::ResourceLimit,
            VaultError::SessionExpired => Self::SessionExpired,
            VaultError::RequestIdReused => Self::RequestIdReused,
            VaultError::NotFound => Self::NotFound,
            VaultError::AlreadyExists => Self::AlreadyExists,
            VaultError::Busy => Self::Busy,
            VaultError::RandomUnavailable => Self::RandomUnavailable,
            VaultError::Storage => Self::Storage,
        }
    }
}

/// Part of the interface: numbers are never reused.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u32)]
pub enum Op {
    /// `[folder]` → `[handle, situation]`: 0 nothing there yet, 1 ready, 2 needs rescue.
    Open = 1,
    /// `[]` → `[]`. The next use of the handle fails.
    Close = 2,
    /// `[password]` → `[]`, leaving it locked.
    Create = 3,
    /// `[route, secret]` → `[session, status]`. Route 1 is the password, 2 the recovery code.
    Unlock = 4,
    /// `[]` → `[]`
    Lock = 5,
    /// `[session]` → `[status, sequence, items, origin?]`
    State = 6,
    /// `[session]` → summaries without any secret value.
    List = 7,
    /// `[session, item, part, index]` → `[text]`. Parts: 1 secret, 2 notes, 3 extra field.
    Reveal = 8,
    /// `[session, item, unix time]` → `[code, seconds left]`
    OneTimeCode = 9,
    /// `[session, request, kind, patch]` → `[item, revision, confirmed]`
    Add = 10,
    /// `[session, request, item, base, patch]` → `[item, revision, confirmed]`. Unlike the others this
    /// is not repeatable: after an unclear result, list again and look.
    Edit = 11,
    /// `[session, request, item, base]` → `[confirmed]`
    Delete = 12,
    /// `[session, route, secret]` → `[code]`
    PrepareRecovery = 13,
    /// `[session, code as typed]` → `[confirmed]`
    ConfirmRecovery = 14,
    /// `[session, route, secret]` → `[code]`
    PrepareRotation = 15,
    /// `[session, code as typed, new password]` → `[confirmed]`, leaving it locked.
    Rotate = 16,
    /// `[session]` → `[]`
    CancelRotation = 17,
    /// `[session, file, route, secret]` → `[items, freshness]`
    Backup = 18,
    /// `[file, route, secret]` → `[items, freshness]`
    VerifyBackup = 19,
    /// `[file, route, secret, new password]` → `[items, freshness]`, leaving it locked.
    Restore = 20,
    /// `[session, file]` → `[items, archived, [[reason, count]...]]`
    PreviewImport = 21,
    /// `[session, request]` → `[confirmed]`
    CommitImport = 22,
    /// `[password]` → `[score, accepted]`. Needs no handle.
    CheckPassword = 23,
    /// `[]` → `[words]`. Needs no handle.
    SuggestPassword = 24,
}

impl Op {
    pub const ALL: [Op; 24] = [
        Op::Open, Op::Close, Op::Create, Op::Unlock, Op::Lock, Op::State, Op::List, Op::Reveal, Op::OneTimeCode, Op::Add, Op::Edit,
        Op::Delete, Op::PrepareRecovery, Op::ConfirmRecovery, Op::PrepareRotation, Op::Rotate, Op::CancelRotation, Op::Backup,
        Op::VerifyBackup, Op::Restore, Op::PreviewImport, Op::CommitImport, Op::CheckPassword, Op::SuggestPassword,
    ];

    fn from_number(n: u32) -> Option<Self> {
        Self::ALL.into_iter().find(|o| *o as u32 == n)
    }
}

type Checkpoints = Box<dyn CheckpointStore + Send>;

struct Slot {
    folder: PathBuf,
    vault: Option<Vault<Store, Checkpoints>>,
    /// The caller only ever sees the number.
    session: Option<(u64, Session)>,
    recovery: Option<NewRecovery>,
    rotation: Option<NewRotation>,
    import: Option<Vec<ItemPayload>>,
}

/// Every open vault. Handles are never reused, so a stale one cannot reach another vault.
#[derive(Default)]
pub struct Service {
    last: AtomicU64,
    slots: Mutex<HashMap<u64, Arc<Mutex<Slot>>>>,
}

/// A panic elsewhere must not make locking impossible.
fn guard<T: ?Sized>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Service {
    pub fn call(&self, handle: u64, op: u32, request: &[u8]) -> Outcome<Reply> {
        let op = Op::from_number(op).ok_or(Code::BadRequest)?;
        let mut r = Request::new(request)?;
        match op {
            Op::Open => return self.open(r),
            Op::CheckPassword => {
                r.tuple(1)?;
                let password = r.text(MESSAGE_MAX)?;
                r.end()?;
                let (score, accepted) = password::check(password);
                return reply(2, 32, |w| _ = w.u64(score.into()).u64(accepted.into()));
            }
            Op::SuggestPassword => {
                r.nothing()?;
                let words = password::passphrase(&OsEntropy)?;
                return reply(1, 256, |w| _ = w.text(&words));
            }
            Op::Close => {
                r.nothing()?;
                let slot = guard(&self.slots).remove(&handle).ok_or(Code::SessionExpired)?;
                guard(&slot).lock();
                return reply(0, 8, |_| ());
            }
            _ => {}
        }
        let slot = guard(&self.slots).get(&handle).cloned().ok_or(Code::SessionExpired)?;
        if op == Op::Unlock {
            return unlock(&slot, r);
        }
        guard(&slot).run(op, r)
    }

    fn open(&self, mut r: Request<'_>) -> Outcome<Reply> {
        r.tuple(1)?;
        let folder = path(&mut r)?;
        r.end()?;
        let mut slot = Slot { folder, vault: None, session: None, recovery: None, rotation: None, import: None };
        let situation = slot.load()?;
        let handle = self.last.fetch_add(1, Ordering::Relaxed) + 1;
        guard(&self.slots).insert(handle, Arc::new(Mutex::new(slot)));
        reply(2, 16, |w| _ = w.u64(handle).u64(situation))
    }
}

/// Holds the vault only before and after the slow password step, so locking never waits for it.
fn unlock(slot: &Mutex<Slot>, mut r: Request<'_>) -> Outcome<Reply> {
    r.tuple(2)?;
    let secret = Secret::read(&mut r)?;
    r.end()?;
    let attempt = {
        let mut slot = guard(slot);
        slot.forget();
        slot.vault()?.begin_unlock()?
    };
    let result = attempt.run(secret.credential())?;
    let mut slot = guard(slot);
    let vault = slot.vault()?;
    let session = vault.finish_unlock(result)?;
    let status = vault.status(&session)?;
    let n = u64::from_le_bytes(random(&OsEntropy)?);
    slot.session = Some((n, session));
    reply(2, 16, |w| _ = w.u64(n).u64(status_number(status)))
}

impl Slot {
    fn files(&self) -> (PathBuf, PathBuf) {
        (self.folder.join("vault.db"), self.folder.join("checkpoint"))
    }

    fn checkpoint(&self) -> Checkpoints {
        Box::new(FileCheckpoint::new(self.files().1))
    }

    fn vault(&mut self) -> Outcome<&mut Vault<Store, Checkpoints>> {
        self.vault.as_mut().ok_or(Code::NotFound)
    }

    fn load(&mut self) -> Outcome<u64> {
        let db = self.files().0;
        let note = self.checkpoint().load()?;
        let present = std::fs::symlink_metadata(&db).is_ok_and(|m| m.len() > 0);
        match (present, note) {
            // Also when creating one stopped halfway: it is safe to repeat.
            (false, None) => Ok(0),
            (false, Some(n)) if !n.established => Ok(0),
            (true, Some(_)) => {
                self.vault = Some(Vault::load(&db, self.checkpoint(), Box::new(OsEntropy))?);
                Ok(1)
            }
            _ => Ok(2),
        }
    }

    fn forget(&mut self) {
        (self.session, self.recovery, self.rotation, self.import) = (None, None, None, None);
    }

    fn lock(&mut self) {
        self.forget();
        if self.vault.as_mut().is_some_and(|v| v.lock().is_err()) {
            self.vault = None; // out of lock numbers: gone is locked too
        }
    }

    fn run(&mut self, op: Op, mut r: Request<'_>) -> Outcome<Reply> {
        match op {
            Op::Lock => {
                r.nothing()?;
                self.lock();
                return reply(0, 8, |_| ());
            }
            Op::Create => {
                r.tuple(1)?;
                let password = strong(r.text(limits::PASSWORD)?)?;
                r.end()?;
                self.start()?;
                create(&self.files().0, &mut self.checkpoint(), password, &OsEntropy)?;
                self.load()?;
                return reply(0, 8, |_| ());
            }
            Op::Restore => {
                r.tuple(4)?;
                let (file, secret) = (path(&mut r)?, Secret::read(&mut r)?);
                let password = strong(r.text(limits::PASSWORD)?)?;
                r.end()?;
                self.start()?;
                let db = self.files().0;
                let done = restore(&file, secret.credential(), None, &db, &mut self.checkpoint(), password, &OsEntropy)?;
                self.load()?;
                return report(&done);
            }
            Op::VerifyBackup => {
                r.tuple(3)?;
                let (file, secret) = (path(&mut r)?, Secret::read(&mut r)?);
                r.end()?;
                let known = self.checkpoint().load()?;
                return report(&verify_backup(&file, secret.credential(), known.as_ref())?);
            }
            _ => {}
        }
        // Everything else belongs to one unlock.
        let count = r.array(8)?;
        let claimed = r.u64()?;
        let expects = |n: usize| if count == n { Ok(()) } else { Err(Code::BadRequest) };
        let (now, session) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        if *now != claimed {
            return Err(Code::SessionExpired);
        }
        let vault = self.vault.as_mut().ok_or(Code::NotFound)?;
        match op {
            Op::State => {
                expects(1)?;
                r.end()?;
                let (status, sequence) = (vault.status(session)?, vault.sequence(session)?);
                let (items, origin) = (vault.items(session)?.len(), vault.origin(session)?);
                reply(4, 32, |w| {
                    w.u64(status_number(status)).u64(sequence).u64(items as u64).array(origin.iter().len());
                    if let Some(o) = origin {
                        w.u64(freshness_number(o.freshness));
                    }
                })
            }
            Op::List => {
                expects(1)?;
                r.end()?;
                list(vault, session)
            }
            Op::Reveal => {
                expects(4)?;
                let (item, part, index) = (ItemId(r.id()?), r.u64()?, r.index()?);
                r.end()?;
                let (_, p) = vault.read(session, item)?;
                let text = match part {
                    1 => &p.secret,
                    2 => &p.notes,
                    3 => &p.fields.get(index).ok_or(Code::NotFound)?.value,
                    _ => return Err(Code::BadRequest),
                };
                reply(1, text.len(), |w| _ = w.text(text))
            }
            Op::OneTimeCode => {
                expects(3)?;
                let (item, now) = (ItemId(r.id()?), r.u64()?);
                r.end()?;
                let (_, p) = vault.read(session, item)?;
                let (code, left) = p.totp.as_ref().and_then(|t| totp_code(t, now)).ok_or(Code::NotFound)?;
                reply(2, 32, |w| _ = w.text(&code).u64(left))
            }
            Op::Add => {
                expects(4)?;
                let request = RequestId(r.id()?);
                let mut p = ItemPayload::new(kind(r.u64()?)?, "");
                change(&mut r, &mut p)?;
                r.end()?;
                // From the request, so a retry names the same item and is recognised as one.
                let item = ItemId(request.0);
                saved(item, vault.put(session, request, item, None, &p)?)
            }
            Op::Edit => {
                expects(5)?;
                let (request, item, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                let (current, mut p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                change(&mut r, &mut p)?;
                r.end()?;
                saved(item, vault.put(session, request, item, Some(base), &p)?)
            }
            Op::Delete => {
                expects(4)?;
                let (request, item, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                r.end()?;
                confirmed(vault.delete(session, request, item, base)?.anchored)
            }
            Op::PrepareRecovery => {
                expects(3)?;
                let secret = Secret::read(&mut r)?;
                r.end()?;
                let (new, code) = vault.prepare_recovery(session, secret.credential())?;
                self.recovery = Some(new);
                reply(1, 128, |w| _ = w.text(&code))
            }
            Op::ConfirmRecovery => {
                expects(2)?;
                let typed = Key::from_code(r.text(limits::PASSWORD)?)?;
                r.end()?;
                let new = self.recovery.as_ref().ok_or(Code::SessionExpired)?;
                let done = vault.confirm_recovery(session, new, &typed)?;
                self.recovery = None;
                confirmed(done)
            }
            Op::PrepareRotation => {
                expects(3)?;
                let secret = Secret::read(&mut r)?;
                r.end()?;
                let (new, code) = vault.prepare_rotation(session, secret.credential())?;
                self.rotation = Some(new);
                reply(1, 128, |w| _ = w.text(&code))
            }
            Op::Rotate => {
                expects(3)?;
                let typed = Key::from_code(r.text(limits::PASSWORD)?)?;
                let password = strong(r.text(limits::PASSWORD)?)?;
                r.end()?;
                let new = self.rotation.take().ok_or(Code::SessionExpired)?;
                let done = vault.rotate(session, new, &typed, password);
                self.lock();
                confirmed(done?)
            }
            Op::CancelRotation => {
                expects(1)?;
                r.end()?;
                vault.cancel_rotation(session)?;
                reply(0, 8, |_| ())
            }
            Op::Backup => {
                expects(4)?;
                let (file, secret) = (path(&mut r)?, Secret::read(&mut r)?);
                r.end()?;
                report(&vault.backup(session, &file, secret.credential())?)
            }
            Op::PreviewImport => {
                expects(2)?;
                let file = path(&mut r)?;
                r.end()?;
                let file = std::fs::File::open(file).map_err(|_| Code::NotFound)?;
                let Import { items, left, archived } = read_1pux(file).map_err(|e| match e {
                    ImportError::NotAnExport => Code::NotAnExport,
                    ImportError::TooLarge => Code::ResourceLimit,
                })?;
                let count = items.len() as u64;
                self.import = Some(items);
                reply(3, 256, |w| {
                    w.u64(count).u64(archived as u64).array(left.len());
                    for (what, n) in &left {
                        w.array(2).u64(left_number(*what)).u64(*n as u64);
                    }
                })
            }
            Op::CommitImport => {
                expects(2)?;
                let request = RequestId(r.id()?);
                r.end()?;
                let items = self.import.as_ref().ok_or(Code::NotFound)?;
                let done = vault.add_all(session, request, items)?;
                self.import = None;
                confirmed(done)
            }
            _ => Err(Code::BadRequest),
        }
    }

    /// A new vault may only be made where there is none.
    fn start(&mut self) -> Outcome<()> {
        if self.vault.is_some() || self.load()? != 0 {
            return Err(Code::AlreadyExists);
        }
        Ok(create_folder(&self.folder)?)
    }
}

fn strong(password: &str) -> Outcome<&[u8]> {
    if password::check(password).1 { Ok(password.as_bytes()) } else { Err(Code::WeakPassword) }
}

fn path(r: &mut Request<'_>) -> Outcome<PathBuf> {
    let p = Path::new(r.text(limits::SHORT_FIELD)?);
    if p.is_absolute() { Ok(p.into()) } else { Err(Code::BadRequest) }
}

enum Secret<'a> {
    Password(&'a [u8]),
    Code(Key<RecoverySecret>),
}

impl<'a> Secret<'a> {
    fn read(r: &mut Request<'a>) -> Outcome<Self> {
        let route = r.u64()?;
        let text = r.text(limits::PASSWORD)?;
        match route {
            1 => Ok(Self::Password(text.as_bytes())),
            2 => Ok(Self::Code(Key::from_code(text)?)),
            _ => Err(Code::BadRequest),
        }
    }

    fn credential(&self) -> Credential<'_> {
        match self {
            Self::Password(p) => Credential::Password(p),
            Self::Code(c) => Credential::Recovery(c),
        }
    }
}

#[cfg(test)]
mod tests;
