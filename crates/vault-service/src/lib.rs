//! The vault as numbered operations on bytes, for callers outside Rust.
//!
//! Messages are arrays with a fixed length, in the same strict encoding as the vault itself.
//! An optional value is an array of none or one. No reply names a key, and no error carries text.

mod files;
mod health;
mod http;
mod kept;
mod password;
mod signing;
mod sync;
mod vaults;
mod wire;

use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use vault_crypto::{DeviceSecret, Key, OsEntropy, PasskeySecret, PasswordHint, RecoverySecret, parse_totp, random, totp_code};
use vault_format::cbor::{Reader, Writer};
use vault_format::{Allows, Field, Freshness, ItemKind, ItemPayload, Passkey, PasskeyKeys, Shelf, Site};
use vault_import::{Import, ImportError};
#[cfg(any(target_os = "macos", target_os = "ios"))]
use vault_platform::KeychainRegistry;
use vault_platform::{CheckpointStore, Registry, place_folder};
use vault_protocol::{
    Credential, Found, NewPasskey, NewRecovery, NewRotation, Report, Saved, Session, Status, Stored, Vault, create, examine, rescue, restore, verify_backup,
};
use vault_store::{Store, create_folder, hold};
use vault_types::*;
use vault_use::form;
use vault_use::passkey::{self, Registration, is_excluded};
use vault_use::rule::Uses;
use vault_use::site::{Origin, from_safari_domain, is_rp_id, is_valid, parse_origin, same_for_owner};
use sync::Theirs;
use wire::*;
use zeroize::Zeroizing;

pub type Reply = Zeroizing<Vec<u8>>;
type Outcome<T> = Result<T, Code>;

/// The largest message either way. An item can be up to 1 MiB, and an answer from the network 4 MiB.
pub const MESSAGE_MAX: usize = 5 * 1024 * 1024;

/// Part of the interface: numbers are never reused.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(i32)]
pub enum Code {
    BadRequest = 1,
    WeakPassword = 2,
    BadOneTimeCode = 3,
    NotAnExport = 4,
    /// The chosen file is not a backup, or is a damaged one. Says nothing about the vault.
    NotABackup = 5,
    /// The address could never match a page, or `whole site` is asked for something nobody registered.
    BadSite = 6,
    /// Not an Ed25519 key without a passphrase, so nothing can be signed with it.
    BadKey = 7,
    /// The name, the number of uses, or a part of what is allowed is not one that a rule can have.
    BadRule = 8,
    /// The item has no secret that can be shown to a server in the way that the rule says.
    BadCredential = 9,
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
    /// The keychain cannot answer now. The vault is neither missing nor damaged: only offer to try again.
    CheckpointUnavailable = 31,
    /// Made by a trial version, from before the format was fixed. It only ever held dummies, and nothing is
    /// lost by leaving it.
    TrialFormat = 32,
    /// What came from the sync server, or from another device, cannot be right. Nothing was taken from it.
    SyncRefused = 33,
    /// Two things that devices have signed cannot both be true. The owner must look at the list of devices.
    SyncConflicting = 34,
    /// This device may not do that, or something else must be sent first.
    SyncNotAllowed = 35,
}

impl From<VaultError> for Code {
    fn from(e: VaultError) -> Self {
        match e {
            VaultError::UnlockFailed => Self::UnlockFailed,
            VaultError::RecoveryNotConfigured => Self::RecoveryNotConfigured,
            VaultError::CodeMistyped => Self::CodeMistyped,
            VaultError::UnsupportedFormat => Self::UnsupportedFormat,
            VaultError::TrialFormat => Self::TrialFormat,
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
            VaultError::CheckpointUnavailable => Self::CheckpointUnavailable,
        }
    }
}

/// Part of the interface: numbers are never reused.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u32)]
pub enum Op {
    /// `[folder, access group]` → `[handle, situation]`: 0 nothing there yet, 1 ready, 2 needs rescue,
    /// 3 made by a trial version, 4 made by a later version.
    /// The notes that show which state is the latest are kept in that keychain access group. An empty
    /// group is refused, except on Android and in a library built for tests (`file-notes`). If the keychain cannot
    /// answer there is no handle: open again later.
    Open = 1,
    /// `[]` → `[]`. The next use of the handle fails.
    Close = 2,
    /// `[password, start over]` → `[]`, leaving it locked. Starting over sets a locked vault aside.
    Create = 3,
    /// `[route, secret]` → `[session, status]`. Route 1 is the password, 2 the recovery code.
    Unlock = 4,
    /// `[]` → `[]`
    Lock = 5,
    /// `[session]` → `[status, sequence, items, origin?, no recovery code]`. The last one only if that is certain.
    State = 6,
    /// `[session]` → summaries without any secret value.
    List = 7,
    /// `[session, item, part, index]` → `[text]`. Parts: 1 secret, 2 notes, 3 extra field, 6 a secret from before, 7
    /// something else from before.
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
    /// `[file, route, secret, new password, set aside]` → `[items, freshness]`, leaving it locked.
    /// Replaces a vault that was refused, or with `set aside` any that is locked. It stays on disk.
    Restore = 20,
    /// `[session, file]` → `[[[title, username, website, twin]...], archived, [[reason, count]...], [row...]]`,
    /// for the owner to choose from. Twin 1 has the site and the user name of an item in the vault, 2 those of
    /// one before it in the file. The rows are the first of a CSV file that were left out, counted from 1.
    PreviewImport = 21,
    /// `[session, request, [number...]]` → `[confirmed]`. The numbers are places in that list, in rising order.
    CommitImport = 22,
    /// `[password]` → `[score, accepted]`. Needs no handle.
    CheckPassword = 23,
    /// `[]` → `[word, word, word, word, word, word]`, to be joined by "-". Needs no handle.
    SuggestPassword = 24,
    /// `[]` → `[[place, last change, in use]...]`: vaults on this disk that `Rescue` could start from.
    ListRescuable = 25,
    /// `[place, route, secret]` → `[readable items, unreadable items, sequence]`. Changes nothing.
    Examine = 26,
    /// `[place, route, secret, new password]` → `[]`, leaving it locked. Moves the readable items of what
    /// was just examined.
    Rescue = 27,
    /// `[password]` → `[session, status, device secret]`
    UnlockEnrolling = 28,
    /// `[device secret]` → `[session, status]`
    UnlockDevice = 29,
    /// `[]` → `[]`
    ForgetDevice = 30,
    /// `[address]` → `[origin?]`: what the address means when it is compared with a page. Needs no handle.
    SiteOrigin = 31,
    /// `[named, page]` → `[origin?, scheme known]`: the page as the owner is shown it. Named 1 is an address,
    /// 2 a host alone, which Safari may give and which does not say whether the page is `https`. Needs no
    /// handle.
    PageOrigin = 32,
    /// `[session, wanted, named, page]` → `[[item, revision, title, username, saved origin]...]`: the logins
    /// that may be used there. Wanted 1 is user name and password, 2 the one-time code, 3 a card, 4 an address. The
    /// last two fit every page that may be filled in at all, and have no saved origin.
    Match = 33,
    /// `[session, wanted, named, page, item, base, unix time]` → `[username, password]` or `[code, seconds
    /// left]`, or `[[name, value]...]` for a card or an address, as `vault_use::form` names them. Compares the item
    /// with the page itself, whatever was listed before.
    Fill = 34,
    /// `[site, [user name, user handle, excluded, algorithms]?]` → `[]`, or why no passkey could be used or
    /// made there. The site is an rp id in its one normal form, the excluded are credential ids, and the
    /// algorithms are COSE numbers without their minus sign. Needs no handle.
    PasskeyCheck = 35,
    /// `[session, site, allowed]` → `[[item, revision, title, user name, credential, user handle]...]`: the
    /// passkeys of exactly that site, and of these credential ids if any are given.
    PasskeyMatch = 36,
    /// `[session, site, client data hash, allowed, item, base, credential]` → `[user handle, authenticator
    /// data, signature]`. Compares everything itself, whatever was listed before. The result states that the
    /// owner was verified, so only a caller who has just done that may ask.
    PasskeySign = 37,
    /// `[session, seconds, site, user name, user handle, excluded, algorithms]` → `[plan, [item, revision,
    /// title, username]?]`: 0 a new item, 1 the passkey of that item once more, as it was made a moment ago and
    /// never used, 2 none, as the site excludes one there. The seconds are as for `SshAnswer`.
    PasskeyPlan = 38,
    /// `[session, seconds, site, user name, user handle, excluded, algorithms, [item, base]?]` →
    /// `[credential, attestation]`, once the passkey is on disk. Only for the plan that the owner was told: a new item, or
    /// the named one once more. States that the owner was verified, like `PasskeySign`.
    PasskeyCreate = 39,
    /// `[session, seconds, message]` → `[answer, result, [rule name, item title] or []]`: one message to the SSH agent and
    /// what goes back, both without their length. Never asks anybody. The seconds are of any clock that only goes
    /// forward. Results: 0 keys listed, 1 signed, 2 not for git, 3 no rule for that key, 4 too many in an
    /// hour, 5 not understood.
    SshAnswer = 40,
    /// `[session, request, item, base, rule]` → `[item, revision, confirmed]`. A rule is `[id, name, uses per
    /// hour, allowed]`, with an empty id for a new one. Allowed is `[1]` for signatures for git, or `[2, host,
    /// port, methods, path, shown, largest body]` for requests over HTTPS. Methods are the sum of 1 GET, 2 HEAD,
    /// 4 POST, 8 PUT, 16 PATCH, 32 DELETE. Shown is `[1]` as a bearer token, `[2]` as user name and password, or
    /// `[3, name]` in a header. Lets others use the item without a question from then on, so only a caller who
    /// has just asked the owner may ask. Not repeatable, like `Edit`.
    SetRule = 41,
    /// `[session, request, item, base, rule id]` → `[item, revision, confirmed]`
    RemoveRule = 42,
    /// `[session, request, title]` → `[item, revision, confirmed]`: a new SSH key that was never outside.
    MakeSshKey = 43,
    /// `[rule]` → `[]`, or `BadRule`. Before the owner is asked, who must only be shown what could be saved.
    /// Needs no handle.
    RuleCheck = 44,
    /// `[session, seconds, rule name, method, path and query, [[name, value]...], body size]` → `[result, [rule
    /// name, item title] or [], [address, [[name, value]...], [secret...]]?]`: whether some program may have this sent, and then
    /// exactly what to send. Never asks anybody. The seconds are as for `SshAnswer`. Results: 1 allowed, 3 no
    /// such rule, 4 too many in an hour, 8 not allowed by the rule. The last header shows the server the
    /// secret, and no answer that holds one of the secrets may be passed on.
    HttpPrepare = 45,
    /// `[session, [secret...], [bytes...]]` → `[held]`: whether one of the texts gives away a secret.
    HttpCheck = 46,
    /// `[session, op://Gluon/item/field]` → `[item, revision, part, index]`, only if exactly one item and one
    /// field have these names. Parts as for `Reveal`, and 4 the one-time code, 5 the user name.
    Locate = 47,
    /// `[session, folder, time, days, old keys may go, [folder...]]` → `[made, items, [old...]]`: a backup without the
    /// owner, in a file named after the time, `20270131-235959`. Made is 0 if the latest one there already
    /// holds all this. Either way the file has been read back, and only then do others go: all but the latest
    /// of a day, and of days before the last so many. With `old keys may go` also those from before a
    /// replacement of the keys, in the folders of before as well. Only files that this made here for this
    /// vault are ever deleted. The folder must exist. Nothing else waits for this, and a lock ends it.
    /// Old tells for the folder, and then for each one of before, whether it still holds a backup from before a
    /// replacement of the keys: 0 none, 1 at least one, 2 unknown, because it could not be looked at.
    /// `IntegrityFailure` means that the vault itself holds something damaged.
    KeepBackup = 48,
    /// `[password]` → `[session, status, device secret, box]`: like `UnlockEnrolling`, for a phone, which ends its
    /// programs at any time. The box goes on disk and the secret to the phone's hardware. Neither opens anything
    /// alone.
    UnlockKeeping = 49,
    /// `[device secret, box]` → `[session, status]`. `UnlockFailed` if they do not belong together or to this vault.
    UnlockKept = 50,
    /// Sync between devices (docs/adr/0008-sync.md), from here to `SyncLeave`. A trial, only for what can be replaced.
    ///
    /// `[session]` → `[situation, [[device, role, this one, came with the Secret Key]...], conflicting]`. Situations: 0 this vault does not
    /// sync, 1 it does, 2 not let in yet, 3 its keys were replaced, so it must be added again as a new device.
    /// Roles: 1 reads, 2 writes, 3 also manages the devices.
    SyncState = 51,
    /// `[session]` → `[]`: starts a group with this device alone.
    SyncFound = 52,
    /// `[session]` → `[group, at, what else the query has, password, [access?, body]?]`, to be sent to the sync server.
    SyncRequest = 53,
    /// `[session, status, body]` → `[outcome]`: the answer to the latest `SyncRequest`. Outcomes: 0 ask again
    /// now, 1 nothing more, 2 ask later, 3 no such group, 4 not let in, 5 the server is full, 6 ask again now,
    /// though nothing has come: there are several groups, and each is asked in turn.
    SyncAnswered = 54,
    /// `[session]` → `[items changed here, [conflict...], [damaged here...], [unusable...], [kept...], trouble,
    /// something to send, percent]`, after the outcome 1. Kept are items from someone else that only they may change, and
    /// that were changed here. Trouble is a code that concerns only what is shared with others, or 0. The
    /// percent are how much of its room on the server the fullest group uses.
    SyncStep = 55,
    /// `[session]` → `[code, place of the request, place of the reply]`. The code is for the screen only.
    SyncInvite = 56,
    /// `[session, request]` → `[digits, reply]`. Uses the code up.
    SyncApplicant = 57,
    /// `[session, role]` → `[]`: adds the device whose digits the owner has just compared, so only a caller who has
    /// asked the owner may ask.
    SyncAdmit = 58,
    /// `[session, code]` → `[request, place of the request, place of the reply]`, on the new device.
    SyncJoin = 59,
    /// `[session, reply]` → `[digits]`
    SyncJoined = 60,
    /// `[session]` → `[]`: the owner has compared the digits here as well.
    SyncConfirm = 61,
    /// `[session, device]` → `[]`
    SyncRemove = 62,
    /// `[session, item]` → `[[version, device, state, title, username, site, differences]...]`: what the owner can
    /// choose from. States: 0 deleted, 1 readable, 2 not readable here. Differences from the item in the vault
    /// are the sum of 1 title, 2 user name, 4 secret, 8 one-time code, 16 sites, 32 notes, 64 fields, 128
    /// passkeys, 256 kind, 1024 favorite, archive, tags or earlier passwords, or 512 if there is none in the vault.
    SyncChoices = 63,
    /// `[session, item, [version...], version?]` → `[]`: these were seen, and this one is wanted, or the one
    /// in the vault.
    SyncChoose = 64,
    /// `[session]` → `[]`: the owner has looked at the devices after `SyncConflicting`, and trusts them.
    SyncSettle = 65,
    /// `[session]` → `[]`: stops here. The other devices are not told.
    SyncLeave = 66,
    /// Sharing single items with other people (docs/adr/0009-sharing.md), from here to `ShareForget`. Needs sync,
    /// and what is decided here goes out with the next `SyncStep`.
    ///
    /// `[session]` → `[[[person, name, devices]...], [[item, person, role]...], [[item, person, role]...], [item...]]`: whom
    /// the owner knows, what goes to them, and what came from them. No devices: they are not in yet. Roles as
    /// for `SyncState`; 0 is being taken back, or has not arrived.
    /// With 4 added, programs of the one who gets it may use it. Last, the items here that no program may use.
    ShareState = 67,
    /// `[session]` → `[code, place of the request, place of the reply]`, for another person to read.
    ShareGreet = 68,
    /// `[session, request]` → `[digits, reply]`. Uses the code up.
    ShareGreeted = 69,
    /// `[session, code]` → `[request, place of the request, place of the reply]`, on the other side.
    ShareAnswer = 70,
    /// `[session, reply]` → `[digits]`
    ShareAnswered = 71,
    /// `[session, name]` → `[]`: the owner has compared the digits, and calls them this. On both sides.
    ShareKeep = 72,
    /// `[session, item, person, role]` → `[]`: 1 they may read it, 2 also change it, 0 it is taken back.
    /// With 4 added to 1 or 2, their programs may use it as well.
    ShareItem = 73,
    /// `[session, item]` → `[]`: gives up what was changed here, where the owner of the item lets others only read.
    ShareFollow = 74,
    /// `[session, person]` → `[]`. Not while something is shared with them.
    ShareForget = 75,
    /// `[session]` → `[[item, favorite, archived, [tag...], [Unix seconds...], [trashed]?, space, created, changed,
    /// [[part, name, hidden, until]...]]...]`: how the owner keeps the items, only of those that have anything of it.
    /// The seconds tell until when each secret from before was in use, the latest first, and the last list what else
    /// was there before: 1 the user name, 2 notes, 3 the field of this name. Times are Unix seconds, and 0 is unknown.
    Shelves = 76,
    /// `[session, request, item, base, favorite, archived, [tag...], keep earlier, trashed, space]` → `[item, revision, confirmed]`.
    /// Unlike `Edit` it leaves the rules, because nothing that they rest on changes. Not repeatable either.
    /// Without `keep earlier` all that was there before is deleted. `BadRequest` if a tag or the space could not be
    /// stored. What is in the trash stays there until `Delete` or `EmptyTrash`.
    Arrange = 77,
    /// `[session]` → `[[item, weak, group, could have a code]...]`: the logins whose password is easy to guess, or used by
    /// several, or whose site takes one-time codes and the item has none. Those with the same password have the same
    /// group, and 0 is for one of its own. Not those in the archive or the trash.
    Review = 78,
    /// `[session]` → `[hint?]`, for the picture that a new device reads. None unless a password opened the vault
    /// since it was loaded.
    PasswordHint = 79,
    /// `[password, hint]` → `[flag]`. Needs no handle. Slow. `UnsupportedFormat` for a hint from a later version.
    PasswordFits = 80,
    /// The Secret Key, with which a new device starts without another one (docs/adr/0012-start-anywhere.md), from
    /// here on. A trial, for dummies only. The code is what the owner keeps.
    ///
    /// `[session]` → `[state]`: 0 none, 1 made, but it opens nothing yet, 2 works, 3 made on another device.
    SpareState = 81,
    /// `[session]` → `[code]`: a new one. Nothing is kept of it here.
    SpareNew = 82,
    /// `[session, code, password]` → `[]`, once the owner has kept the code: it takes the place of an earlier one.
    /// Slow. `UnlockFailed` if this is not the password of the vault.
    SpareMake = 83,
    /// `[session]` → `[code]`, on the device that made it. The caller asks the owner first.
    SpareShow = 84,
    /// `[session, code, password, role]` → `[]`: starts to join the devices of this Secret Key. Slow. Go on with
    /// `SpareRequest` until `SpareAnswered` gives 1.
    SpareEnter = 85,
    /// `[session]` → `[[method, path, password, [header, value]?, body]?, something to send]`, for the sync server.
    /// While not joining, ask after `SyncStep` has nothing more to send. If there is something now, go on there.
    SpareRequest = 86,
    /// `[session, status, body]` → `[outcome]`, as for `SyncAnswered`. While joining, 1: this device is in, 3: no
    /// such Secret Key, or another password, 4: the Secret Key is no longer in use.
    SpareAnswered = 87,
    /// `[session, request, item, base, title]` → `[item, revision, confirmed]`: a second item like this one, without its
    /// passkeys, its rules and what was there before. Repeating it with the same request saves only once.
    Duplicate = 88,
    /// `[session, before]` → `[how many]`: deletes what was put in the trash before this Unix time, for good.
    EmptyTrash = 89,
    /// `[session, site, password]` → `[]`: a password that was made, in case it is never saved. The latest 50 stay, and
    /// none for longer than 30 days.
    KeepMade = 90,
    /// `[session]` → `[[item, revision, site, Unix seconds]...]`, the latest first. `Reveal` shows one, and `Delete` ends it.
    ListMade = 91,
    /// `[session]` → `[[item, revision, five digits]...]`: the logins, each with what Have I Been Pwned is asked about its password.
    /// That service then gives all that begin the same. Sending it is up to the caller, and only if the owner wants it.
    LeakPrefixes = 92,
    /// `[session, item, base, answer]` → `[times]`: how often the password was seen in leaks, by that answer.
    LeakCount = 93,
    /// `[session, item]` → `[[file, name, bytes, whole]...]`. One that is not whole is still on its way from another device.
    Files = 94,
    /// `[session, file, item, base, name, path]` → `[item, revision, confirmed]`: puts the file at `path` to the item, which may
    /// change by it. `file` is new, and names it: the same again changes nothing. `ResourceLimit`: it is, or all together are, too large.
    AddFile = 95,
    /// `[session, item, file, path]` → `[]`: writes it to `path`, where nothing may be yet. It is no longer encrypted there.
    SaveFile = 96,
    /// `[session, item, base, file]` → `[confirmed]`: for good. It does not go to the trash.
    RemoveFile = 97,
    /// The owner's own passkey, which opens this vault (docs/adr/0016-passkey.md), from here on. Not to be confused
    /// with the passkeys for sites that the vault holds.
    ///
    /// `[session, password]` → `[salt]`. Slow. `UnlockFailed` if this is not the password of the vault.
    OwnPasskeyNew = 98,
    /// `[session, credential, secret]` → `[box]`, once after `OwnPasskeyNew`: the secret is what that passkey makes of
    /// the salt. The box goes on the disk of this device, and opens nothing without the passkey.
    OwnPasskeyKeep = 99,
    /// `[box]` → `[credential, salt]`: what to ask the owner's passkey for. `NotFound` if it is not for this vault, or
    /// not any more.
    OwnPasskeyWanted = 100,
    /// `[secret, box]` → `[session, status, device secret]`, like `UnlockEnrolling`.
    UnlockOwnPasskey = 101,
    /// The vaults that the items are sorted into (docs/adr/0017-vaults.md), from here to `DropVault`. What
    /// `Shelves` and `Arrange` call the place of an item names one of them.
    ///
    /// `[session]` → `[[vault, name, items]...]`, by name. First the one that everybody has, which is called nothing and has
    /// no name until the owner gives it one. Without those in the archive or the trash.
    Vaults = 102,
    /// `[session, vault?, name]` → `[vault]`: names it, or makes a new one. `AlreadyExists` if another one is called that.
    NameVault = 103,
    /// `[session, vault, trash]` → `[how many]`: what is in it goes to the one that everybody has, with `trash` into the trash,
    /// and then it is gone.
    DropVault = 104,
    /// Sharing a whole vault, with what comes into it later (docs/adr/0018-shared-vaults.md). Here to the next one belong to
    /// those from `ShareState` on. What came from others keeps the vault that it is in: `Arrange` refuses with
    /// `SyncNotAllowed` to take it out, and all that changes it where the owner lets others only read.
    ///
    /// `[session, vault, person, role]` → `[]`: as for `ShareItem`. Not the one that everybody has.
    ShareVault = 105,
    /// `[session]` → `[[[vault, person, role]...], [[vault, person, role]...]]`: what goes to others, and what came from them.
    ShareVaults = 106,
}

impl Op {
    pub const ALL: [Op; 106] = [
        Op::Open, Op::Close, Op::Create, Op::Unlock, Op::Lock, Op::State, Op::List, Op::Reveal, Op::OneTimeCode, Op::Add, Op::Edit,
        Op::Delete, Op::PrepareRecovery, Op::ConfirmRecovery, Op::PrepareRotation, Op::Rotate, Op::CancelRotation, Op::Backup,
        Op::VerifyBackup, Op::Restore, Op::PreviewImport, Op::CommitImport, Op::CheckPassword, Op::SuggestPassword,
        Op::ListRescuable, Op::Examine, Op::Rescue, Op::UnlockEnrolling, Op::UnlockDevice, Op::ForgetDevice, Op::SiteOrigin,
        Op::PageOrigin, Op::Match, Op::Fill, Op::PasskeyCheck, Op::PasskeyMatch, Op::PasskeySign, Op::PasskeyPlan, Op::PasskeyCreate,
        Op::SshAnswer, Op::SetRule, Op::RemoveRule, Op::MakeSshKey, Op::RuleCheck, Op::HttpPrepare, Op::HttpCheck, Op::Locate,
        Op::KeepBackup, Op::UnlockKeeping, Op::UnlockKept, Op::SyncState, Op::SyncFound, Op::SyncRequest, Op::SyncAnswered,
        Op::SyncStep, Op::SyncInvite,
        Op::SyncApplicant, Op::SyncAdmit, Op::SyncJoin, Op::SyncJoined, Op::SyncConfirm, Op::SyncRemove, Op::SyncChoices,
        Op::SyncChoose, Op::SyncSettle, Op::SyncLeave, Op::ShareState, Op::ShareGreet, Op::ShareGreeted, Op::ShareAnswer,
        Op::ShareAnswered, Op::ShareKeep, Op::ShareItem, Op::ShareFollow, Op::ShareForget,
        Op::Shelves, Op::Arrange, Op::Review, Op::PasswordHint, Op::PasswordFits,
        Op::SpareState, Op::SpareNew, Op::SpareMake, Op::SpareShow, Op::SpareEnter, Op::SpareRequest, Op::SpareAnswered,
        Op::Duplicate, Op::EmptyTrash, Op::KeepMade, Op::ListMade, Op::LeakPrefixes, Op::LeakCount,
        Op::Files, Op::AddFile, Op::SaveFile, Op::RemoveFile,
        Op::OwnPasskeyNew, Op::OwnPasskeyKeep, Op::OwnPasskeyWanted, Op::UnlockOwnPasskey,
        Op::Vaults, Op::NameVault, Op::DropVault, Op::ShareVault, Op::ShareVaults,
    ];

    fn from_number(n: u32) -> Option<Self> {
        Self::ALL.into_iter().find(|o| *o as u32 == n)
    }
}

type Checkpoints = Box<dyn CheckpointStore + Send>;

struct Slot {
    root: PathBuf,
    registry: Box<dyn Registry>,
    vault: Option<Vault<Store, Checkpoints>>,
    /// The caller only ever sees the number.
    session: Option<(u64, Session)>,
    recovery: Option<NewRecovery>,
    rotation: Option<NewRotation>,
    passkey: Option<NewPasskey>,
    /// Each with the pieces of its files.
    import: Option<Vec<(ItemPayload, Vec<ItemPayload>)>>,
    /// What the owner was shown before a rescue, and where.
    found: Option<(Option<PlaceId>, Found)>,
    /// Has the keys of this device, so it goes with the session.
    sync: sync::Syncing,
    uses: Arc<Mutex<Uses>>,
    fresh: Arc<Mutex<Fresh>>,
    /// The vault in use was not accepted, and no unlock has succeeded since. A wrong password in
    /// between changes nothing.
    refused: bool,
}

/// Which vault in use may be replaced. None is ever deleted.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Replacing {
    Nothing,
    Refused,
    /// The owner said so. Without this, a forgotten password would make every backup useless.
    Locked,
}

/// The file is there but cannot be used, now or later. Unlike a busy or failing disk, trying again
/// does not help, so the owner must get to the ways out.
fn unusable(e: Code) -> bool {
    matches!(e, Code::IntegrityFailure | Code::UnsupportedFormat | Code::TrialFormat | Code::ResourceLimit)
}

/// What is on disk.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Situation {
    NothingYet = 0,
    Ready = 1,
    NeedsRescue = 2,
    Trial = 3,
    /// Nothing is wrong with it. This program is too old for it.
    Newer = 4,
}

/// Every open vault. Handles are never reused, so a stale one cannot reach another vault.
#[derive(Default)]
pub struct Service {
    last: AtomicU64,
    slots: Mutex<HashMap<u64, Arc<Mutex<Slot>>>>,
    /// Not of one vault: neither locking nor opening it afresh may start a new count.
    uses: Arc<Mutex<Uses>>,
    fresh: Arc<Mutex<Fresh>>,
}

fn unix_time() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// What `KeepMade` holds on to.
const MADE: usize = 50;
const MADE_SECONDS: u64 = 30 * 24 * 60 * 60;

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
            Op::PasswordFits => {
                r.tuple(2)?;
                let (password, hint) = (r.text(limits::PASSWORD)?, PasswordHint::decode(r.anything()?)?);
                r.end()?;
                let fits = !password.is_empty() && hint.fits(password.as_bytes())?;
                return reply(1, 8, |w| _ = w.u64(fits.into()));
            }
            Op::SuggestPassword => {
                r.nothing()?;
                let words = password::passphrase(&OsEntropy)?;
                return reply(words.len(), 256, |w| words.iter().for_each(|word| _ = w.text(word)));
            }
            Op::SiteOrigin => {
                r.tuple(1)?;
                let origin = parse_origin(r.text(limits::SHORT_FIELD)?, true).map(|o| o.to_string());
                r.end()?;
                return reply(1, 512, |w| {
                    w.array(origin.iter().len());
                    if let Some(o) = &origin {
                        w.text(o);
                    }
                });
            }
            Op::PageOrigin => {
                r.tuple(2)?;
                let (origin, known) = r.page()?;
                r.end()?;
                return reply(2, 512, |w| {
                    w.array(origin.iter().len());
                    if let Some(o) = &origin {
                        w.text(&o.to_string());
                    }
                    w.u64(known.into());
                });
            }
            Op::PasskeyCheck => {
                r.tuple(2)?;
                let site = r.site()?;
                let wish = r.some(|r| {
                    r.tuple(4)?;
                    r.wish(site)
                })?;
                r.end()?;
                if let Some(w) = &wish {
                    passkey::check(&w.asked())?;
                }
                return reply(0, 8, |_| ());
            }
            Op::RuleCheck => {
                r.tuple(1)?;
                let (_, rule) = r.rule()?;
                r.end()?;
                return if signing::is_usable(&rule) { reply(0, 8, |_| ()) } else { Err(Code::BadRule) };
            }
            Op::Close => {
                r.nothing()?;
                let slot = guard(&self.slots).remove(&handle).ok_or(Code::SessionExpired)?;
                let mut slot = guard(&slot);
                slot.lock();
                // A backup that waits for its disk still holds the slot. The file must be free at once.
                slot.vault = None;
                return reply(0, 8, |_| ());
            }
            _ => {}
        }
        let slot = guard(&self.slots).get(&handle).cloned().ok_or(Code::SessionExpired)?;
        if matches!(op, Op::Unlock | Op::UnlockEnrolling | Op::UnlockKeeping) {
            return unlock(&slot, op, r);
        }
        if op == Op::PreviewImport {
            return preview_import(&slot, r);
        }
        if op == Op::HttpCheck {
            return http::check(&slot, r);
        }
        if op == Op::KeepBackup {
            return kept::keep(&slot, r);
        }
        let mut slot = guard(&slot);
        let done = slot.run(op, r);
        if done.as_ref().is_err_and(|e| *e == Code::Indeterminate) {
            // Its view of the file may no longer hold. The next unlock opens the file afresh.
            slot.lock();
            slot.vault = None;
        }
        done
    }

    fn open(&self, mut r: Request<'_>) -> Outcome<Reply> {
        r.tuple(2)?;
        let (root, group) = (path(&mut r)?, r.text(limits::SHORT_FIELD)?);
        r.end()?;
        let registry = if group.is_empty() { without_keychain(&root)? } else { in_keychain(group)? };
        self.start(root, registry)
    }

    fn start(&self, root: PathBuf, registry: Box<dyn Registry>) -> Outcome<Reply> {
        let mut slot = Slot { root, registry, vault: None, session: None, recovery: None, rotation: None, passkey: None, import: None, found: None, sync: Default::default(), uses: self.uses.clone(), fresh: self.fresh.clone(), refused: false };
        let situation = slot.load()? as u64;
        let handle = self.last.fetch_add(1, Ordering::Relaxed) + 1;
        guard(&self.slots).insert(handle, Arc::new(Mutex::new(slot)));
        reply(2, 16, |w| _ = w.u64(handle).u64(situation))
    }
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn in_keychain(group: &str) -> Outcome<Box<dyn Registry>> {
    Ok(Box::new(KeychainRegistry::new(group)))
}

/// Elsewhere there is none, and nothing weaker takes its place by itself.
#[cfg(not(any(target_os = "macos", target_os = "ios")))]
fn in_keychain(_: &str) -> Outcome<Box<dyn Registry>> {
    Err(Code::BadRequest)
}

#[cfg(any(test, feature = "file-notes", target_os = "android"))]
fn without_keychain(root: &Path) -> Outcome<Box<dyn Registry>> {
    Ok(Box::new(vault_platform::FileRegistry::new(root.into())))
}

#[cfg(not(any(test, feature = "file-notes", target_os = "android")))]
fn without_keychain(_: &Path) -> Outcome<Box<dyn Registry>> {
    Err(Code::BadRequest)
}

/// Holds the vault only before and after the slow password step, so locking never waits for it.
fn unlock(slot: &Mutex<Slot>, op: Op, mut r: Request<'_>) -> Outcome<Reply> {
    let enrolling = op != Op::Unlock;
    let secret = if enrolling {
        r.tuple(1)?;
        Secret::Password(r.text(limits::PASSWORD)?.as_bytes())
    } else {
        r.tuple(2)?;
        Secret::read(&mut r)?
    };
    r.end()?;
    let attempt = {
        let mut slot = guard(slot);
        slot.forget();
        let begun = slot.ready()?.begin_unlock();
        slot.judge(begun)?
    };
    let mut result = attempt.run(secret.credential())?;
    let device = if enrolling { Some(result.enroll_device(&OsEntropy)?) } else { None };
    let mut slot = guard(slot);
    let finished = slot.vault.as_mut().ok_or(Code::SessionExpired)?.finish_unlock(result);
    let session = slot.judge(finished)?;
    let (n, status) = slot.begin(session)?;
    match device {
        None => reply(2, 16, |w| _ = w.u64(n).u64(status)),
        Some(d) if op == Op::UnlockKeeping => {
            let kept = slot.vault.as_ref().and_then(Vault::device_box).ok_or(Code::NotFound)?;
            reply(4, 64 + kept.len(), |w| _ = w.u64(n).u64(status).bytes(&*d.expose()).bytes(&kept))
        }
        Some(d) => reply(3, 64, |w| _ = w.u64(n).u64(status).bytes(&*d.expose())),
    }
}

/// The file may be on a drive that stopped answering, so it is read without holding the vault: a lock
/// must never wait for it.
fn preview_import(slot: &Mutex<Slot>, mut r: Request<'_>) -> Outcome<Reply> {
    r.tuple(2)?;
    let (claimed, file) = (r.u64()?, path(&mut r)?);
    r.end()?;
    guard(slot).current(claimed)?;
    let file = std::fs::File::open(file).map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => Code::NotFound,
        _ => Code::Storage,
    })?;
    let import = vault_import::read(file).map_err(|e| match e {
        ImportError::NotAnExport => Code::NotAnExport,
        ImportError::TooLarge => Code::ResourceLimit,
    })?;
    keep_import(slot, claimed, import)
}

/// What the list of an import says of an item: title, username and site, each with at most `max` bytes.
fn names(p: &ItemPayload, max: usize) -> [&str; 3] {
    [p.title.as_str(), &p.username, p.urls.first().map_or("", |u| &u.url)].map(|s| &s[..s.floor_char_boundary(max)])
}

/// Every site of the item, together with its user name.
fn accounts(p: &ItemPayload) -> impl Iterator<Item = (String, String)> {
    p.urls.iter().map(|u| (same_for_owner(&u.url), p.username.clone()))
}

/// More would help nobody to find them.
const ROWS_TOLD: usize = 20;

/// Only for the session that asked: after a lock, nothing that was read may stay.
fn keep_import(slot: &Mutex<Slot>, claimed: u64, import: Import) -> Outcome<Reply> {
    let Import { mut items, left, archived, rows, files } = import;
    // Now and not when they are saved, so that a repeated request still says the same.
    let now = unix_time();
    for s in items.iter_mut().map(|p| &mut p.shelf) {
        s.created = if s.created == 0 { now } else { s.created };
        s.changed = s.changed.max(s.created);
    }
    // As the times: new names now, and the same ones again when the request is repeated.
    let mut theirs: Vec<Vec<ItemPayload>> = items.iter().map(|_| vec![]).collect();
    for f in files {
        let binder = *items[f.item].shelf.binder.get_or_insert(random(&OsEntropy)?);
        theirs[f.item].extend(files::cut(binder, random(&OsEntropy)?, &f.name, &f.data)?);
    }
    let shown = |max: usize| items.iter().map(|p| names(p, max).map(str::len).iter().sum::<usize>() + 16).sum::<usize>();
    // An answer that is too large reaches nobody. What is imported stays whole.
    let max = if shown(limits::SHORT_FIELD) <= MESSAGE_MAX - 1024 { limits::SHORT_FIELD } else { 160 };
    let room = shown(max) + 512;
    let mut slot = guard(slot);
    let session = slot.current(claimed)?;
    let vault = slot.vault.as_ref().ok_or(Code::SessionExpired)?;
    vaults::arriving(vault, session, &mut items)?;
    let mut here = HashSet::new();
    for id in vault.items(session)? {
        match vault.look(session, id) {
            Ok((_, Stored::Item(p))) => here.extend(accounts(&p)),
            Ok(_) | Err(VaultError::IntegrityFailure | VaultError::ResourceLimit) => {} // as in a list
            Err(e) => return Err(e.into()),
        }
    }
    let mut before = HashSet::new();
    let mut twins = Vec::with_capacity(items.len());
    for p in &items {
        let own: Vec<_> = accounts(p).collect();
        let has = |all: &HashSet<_>| own.iter().any(|a| all.contains(a));
        twins.push(if has(&here) { 1 } else { u64::from(has(&before)) * 2 });
        before.extend(own);
    }
    let items = slot.import.insert(items.into_iter().zip(theirs).collect());
    reply(4, room, |w| {
        w.array(items.len());
        for ((p, _), twin) in items.iter().zip(twins) {
            let [title, username, site] = names(p, max);
            w.array(4).text(title).text(username).text(site).u64(twin);
        }
        w.u64(archived as u64).array(left.len());
        for (what, n) in &left {
            w.array(2).u64(left_number(*what)).u64(*n as u64);
        }
        w.array(rows.len().min(ROWS_TOLD));
        for row in rows.iter().take(ROWS_TOLD) {
            w.u64(*row as u64);
        }
    })
}

impl Slot {
    /// The session, if the caller means this one.
    fn current(&self, claimed: u64) -> Outcome<&Session> {
        self.session.as_ref().filter(|(now, _)| *now == claimed).map(|(_, s)| s).ok_or(Code::SessionExpired)
    }

    /// None stands for the place used before there were several.
    fn database(&self, place: Option<PlaceId>) -> PathBuf {
        place.map_or(self.root.clone(), |p| place_folder(&self.root, p)).join("vault.db")
    }

    fn load(&mut self) -> Outcome<Situation> {
        self.vault = None;
        match self.try_load() {
            Err(Code::UnsupportedFormat) => Ok(Situation::Newer),
            Err(e) if unusable(e) => Ok(Situation::NeedsRescue),
            other => other,
        }
    }

    fn try_load(&mut self) -> Outcome<Situation> {
        let Some(place) = self.registry.current()? else {
            return Ok(if self.rescuable()?.is_empty() { Situation::NothingYet } else { Situation::NeedsRescue });
        };
        let (db, note) = (self.database(Some(place)), self.registry.checkpoint(place));
        if !has_content(&db) {
            return Ok(Situation::NeedsRescue);
        }
        match note.load() {
            Ok(Some(_)) => {}
            Ok(None) => return Ok(Situation::NeedsRescue),
            // Only if both say so. A file alone could claim it, to have a vault given up that is in use.
            Err(VaultError::TrialFormat) if Store::open(&db).err() == Some(VaultError::TrialFormat) => return Ok(Situation::Trial),
            Err(e) => return Err(e.into()),
        }
        self.vault = Some(Vault::load(&db, note, Box::new(OsEntropy))?);
        Ok(Situation::Ready)
    }

    /// The vault, opened again if something had to let go of it.
    fn ready(&mut self) -> Outcome<&mut Vault<Store, Checkpoints>> {
        if self.vault.is_none() {
            match self.load()? {
                Situation::NeedsRescue => return Err(Code::AnchorMissing),
                Situation::Trial => return Err(Code::TrialFormat),
                Situation::Newer => return Err(Code::UnsupportedFormat),
                Situation::NothingYet | Situation::Ready => {}
            }
        }
        self.vault.as_mut().ok_or(Code::NotFound)
    }

    /// Remembers whether the vault itself was refused, as opposed to the password.
    fn judge<T>(&mut self, result: Result<T>) -> Outcome<T> {
        let result = result.map_err(Code::from);
        self.refused |= result.as_ref().is_err_and(|e| unusable(*e) || matches!(e, Code::RollbackRejected | Code::AnchorMissing));
        result
    }

    fn begin(&mut self, session: Session) -> Outcome<(u64, u64)> {
        let status = self.vault.as_ref().ok_or(Code::NotFound)?.status(&session)?;
        let n = u64::from_le_bytes(random(&OsEntropy)?);
        self.session = Some((n, session));
        self.refused = false;
        Ok((n, status_number(status)))
    }

    /// The vault in use, or none if its name cannot be read.
    fn named(&self) -> Outcome<Option<PlaceId>> {
        match self.registry.current().map_err(Code::from) {
            Err(e) if unusable(e) => Ok(None),
            other => other,
        }
    }

    /// Every stored vault, the one in use first, then the latest.
    fn rescuable(&self) -> Outcome<Vec<(Option<PlaceId>, u64, bool)>> {
        let current = self.named()?;
        let mut all = Vec::new();
        let mut look = |place: Option<PlaceId>| {
            let db = self.database(place);
            if has_content(&db) {
                let changed = std::fs::metadata(&db).and_then(|m| m.modified()).ok();
                let seconds = changed.and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map_or(0, |d| d.as_secs());
                all.push((place, seconds, place.is_some() && place == current));
            }
        };
        look(None);
        let names = match std::fs::read_dir(self.root.join("vaults")) {
            Ok(names) => names,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(all),
            Err(_) => return Err(Code::Storage),
        };
        for name in names {
            let name = name.map_err(|_| Code::Storage)?.file_name();
            if let Some(place) = name.to_str().and_then(PlaceId::from_name) {
                look(Some(place));
            }
        }
        all.sort_by_key(|(place, changed, current)| (!current, std::cmp::Reverse(*changed), *place));
        Ok(all)
    }

    /// Builds a vault in a place of its own and only then puts it in use. Whatever was in use stays on
    /// disk.
    fn build(&mut self, replacing: Replacing, make: impl FnOnce(&Path, &mut Checkpoints) -> Outcome<()>) -> Outcome<()> {
        if self.session.is_some() {
            return Err(Code::AlreadyExists);
        }
        create_folder(&self.root)?;
        let _only_one = hold(&self.root.join("vaults"))?;
        let refused = self.refused;
        let allowed = match self.load()? {
            Situation::NothingYet => true,
            Situation::NeedsRescue | Situation::Trial | Situation::Newer => replacing != Replacing::Nothing,
            Situation::Ready => replacing == Replacing::Locked || replacing == Replacing::Refused && refused,
        };
        if !allowed {
            return Err(Code::AlreadyExists);
        }
        self.forget();
        self.vault = None; // a rescue reads its file
        let before = self.registry.current();
        let place = PlaceId(random(&OsEntropy)?);
        let (folder, db) = (place_folder(&self.root, place), self.database(Some(place)));
        create_folder(&folder)?;
        let made = make(&db, &mut self.registry.checkpoint(place));
        if made.is_err() {
            let _ = std::fs::remove_dir_all(&folder); // ours alone, and never named
        }
        made?;
        if let Err(e) = self.registry.set_current(place) {
            // If the name is certainly still the one before, nobody will ever look for the new vault.
            if before.is_ok() && self.registry.current() == before {
                let _ = std::fs::remove_dir_all(&folder);
            } else {
                self.refused = false; // that was about the vault before it
            }
            return Err(e.into());
        }
        (self.refused, self.found) = (false, None);
        self.load()?;
        Ok(())
    }

    fn forget(&mut self) {
        (self.session, self.recovery, self.rotation, self.import) = (None, None, None, None);
        self.passkey = None;
        self.sync = Default::default();
    }

    fn lock(&mut self) {
        self.forget();
        self.found = None;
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
                r.tuple(2)?;
                let password = strong(r.text(limits::PASSWORD)?)?;
                let replacing = if r.flag()? { Replacing::Locked } else { Replacing::Nothing };
                r.end()?;
                self.build(replacing, |db, note| Ok(create(db, note, password, &OsEntropy)?))?;
                return reply(0, 8, |_| ());
            }
            Op::Restore => {
                r.tuple(5)?;
                let (file, secret) = (path(&mut r)?, Secret::read(&mut r)?);
                let password = strong(r.text(limits::PASSWORD)?)?;
                let replacing = if r.flag()? { Replacing::Locked } else { Replacing::Refused };
                r.end()?;
                let mut done = None;
                self.build(replacing, |db, note| {
                    done = Some(restore(&file, secret.credential(), None, db, note, password, &OsEntropy).map_err(about_backup)?);
                    Ok(())
                })?;
                return report(&done.ok_or(Code::Storage)?);
            }
            Op::VerifyBackup => {
                r.tuple(3)?;
                let (file, secret) = (path(&mut r)?, Secret::read(&mut r)?);
                r.end()?;
                let note = self.named()?.map(|place| self.registry.checkpoint(place).load().map_err(Code::from));
                let known = match note {
                    Some(Err(e)) if !unusable(e) => return Err(e),
                    Some(Ok(known)) => known,
                    _ => None,
                };
                return report(&verify_backup(&file, secret.credential(), known.as_ref()).map_err(about_backup)?);
            }
            Op::ListRescuable => {
                r.nothing()?;
                let all = self.rescuable()?;
                return reply(all.len(), all.len() * 32, |w| {
                    for (place, changed, current) in &all {
                        w.array(3).bytes(place.as_ref().map_or(&[], |p| &p.0)).u64(*changed).u64((*current).into());
                    }
                });
            }
            Op::Examine => {
                r.tuple(3)?;
                let (place, secret) = (r.place()?, Secret::read(&mut r)?);
                r.end()?;
                self.found = None;
                self.release()?;
                let found = examine(&self.database(place), secret.credential()).map_err(|e| self.about_refused(place, e))?;
                let (items, lost, sequence) = (found.items as u64, found.lost.len() as u64, found.sequence);
                self.found = Some((place, found));
                return reply(3, 32, |w| _ = w.u64(items).u64(lost).u64(sequence));
            }
            Op::Rescue => {
                r.tuple(4)?;
                let (place, secret) = (r.place()?, Secret::read(&mut r)?);
                let password = strong(r.text(limits::PASSWORD)?)?;
                r.end()?;
                let shown = self.found.clone().filter(|(p, _)| *p == place).ok_or(Code::NotFound)?.1;
                let refused = self.database(place);
                let mut why = None;
                let done = self.build(Replacing::Refused, |db, note| {
                    rescue(&refused, secret.credential(), shown, db, note, password, &OsEntropy).map_err(|e| {
                        why = Some(e);
                        e.into()
                    })
                });
                done.map_err(|e| why.map_or(e, |why| self.about_refused(place, why)))?;
                return reply(0, 8, |_| ());
            }
            Op::UnlockDevice => {
                r.tuple(1)?;
                let secret = r.device_secret()?;
                r.end()?;
                self.forget();
                let opened = self.ready()?.unlock_device(&secret);
                let session = self.judge(opened)?;
                let (n, status) = self.begin(session)?;
                return reply(2, 16, |w| _ = w.u64(n).u64(status));
            }
            Op::UnlockKept => {
                r.tuple(2)?;
                let (secret, kept) = (r.device_secret()?, r.kept_box()?);
                r.end()?;
                self.forget();
                let opened = self.ready()?.unlock_kept(kept, &secret);
                let session = self.judge(opened)?;
                let (n, status) = self.begin(session)?;
                return reply(2, 16, |w| _ = w.u64(n).u64(status));
            }
            Op::OwnPasskeyWanted => {
                r.tuple(1)?;
                let kept = r.passkey_box()?;
                r.end()?;
                let (credential, salt) = self.ready()?.passkey_wanted(kept)?;
                return reply(2, 1100, |w| _ = w.bytes(&credential).bytes(&salt));
            }
            Op::UnlockOwnPasskey => {
                r.tuple(2)?;
                let (secret, kept) = (r.passkey_secret()?, r.passkey_box()?);
                r.end()?;
                self.forget();
                let opened = self.ready()?.open_by_passkey(kept, &secret);
                let mut result = self.judge(opened)?;
                let device = result.enroll_device(&OsEntropy)?;
                let finished = self.ready()?.finish_unlock(result);
                let session = self.judge(finished)?;
                let (n, status) = self.begin(session)?;
                return reply(3, 64, |w| _ = w.u64(n).u64(status).bytes(&*device.expose()));
            }
            Op::ForgetDevice => {
                r.nothing()?;
                if let Some(v) = &mut self.vault {
                    v.forget_device();
                }
                return reply(0, 8, |_| ());
            }
            _ => {}
        }
        // Everything else belongs to one unlock.
        let count = r.array(10)?;
        let claimed = r.u64()?;
        let expects = |n: usize| if count == n { Ok(()) } else { Err(Code::BadRequest) };
        let (now, _) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        if *now != claimed {
            return Err(Code::SessionExpired);
        }
        if (Op::SyncState as u32..=Op::ShareForget as u32).contains(&(op as u32)) || (Op::SpareState as u32..=Op::SpareAnswered as u32).contains(&(op as u32))
            || matches!(op, Op::ShareVault | Op::ShareVaults)
        {
            return self.sync(op, count, r);
        }
        // All ways of programs to an item. A rule may be from before its owner took the permission back.
        let others = if matches!(op, Op::SetRule | Op::Locate | Op::HttpPrepare | Op::SshAnswer) { self.barred()? } else { vec![] };
        // All that changes what is in a vault. An error counts only for what is in one of someone else.
        let theirs = match op {
            Op::Edit | Op::Arrange | Op::Delete | Op::AddFile | Op::RemoveFile | Op::DropVault => self.theirs(),
            _ => Ok(Theirs::default()),
        };
        let (_, session) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        let vault = self.vault.as_mut().ok_or(Code::NotFound)?;
        match op {
            Op::State => {
                expects(1)?;
                r.end()?;
                let (status, sequence) = (vault.status(session)?, vault.sequence(session)?);
                let (items, origin) = (vault.items(session)?.len(), vault.origin(session)?);
                let without_code = vault.has_recovery(session) == Ok(false);
                reply(5, 32, |w| {
                    w.u64(status_number(status)).u64(sequence).u64(items as u64).array(origin.iter().len());
                    if let Some(o) = origin {
                        w.u64(freshness_number(o.freshness));
                    }
                    w.u64(without_code.into());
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
                    6 => &p.shelf.earlier.get(index).ok_or(Code::NotFound)?.secret,
                    7 => &p.shelf.replaced.get(index).ok_or(Code::NotFound)?.value,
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
            Op::Match => {
                expects(4)?;
                let (wanted, (page, _)) = (r.wanted()?, r.page()?);
                r.end()?;
                usable(vault, session, wanted, &page.ok_or(Code::BadSite)?)
            }
            Op::Fill => {
                expects(7)?;
                let (wanted, (page, _)) = (r.wanted()?, r.page()?);
                let (item, base, now) = (ItemId(r.id()?), RevisionId(r.id()?), r.u64()?);
                r.end()?;
                let page = page.ok_or(Code::BadSite)?;
                let (current, p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                // Here and not only in the list, so that no caller can bring an item to another page.
                if wanted.fits(&p, &page).is_none() {
                    return Err(Code::NotFound);
                }
                match wanted {
                    Wanted::Password => reply(2, p.username.len() + p.secret.len(), |w| _ = w.text(&p.username).text(&p.secret)),
                    Wanted::Code => {
                        let (code, left) = p.totp.as_ref().and_then(|t| totp_code(t, now)).ok_or(Code::NotFound)?;
                        reply(2, 32, |w| _ = w.text(&code).u64(left))
                    }
                    Wanted::Card | Wanted::Address => {
                        let parts = form::parts(&p);
                        reply(parts.len(), parts.iter().map(|(n, v)| n.len() + v.len() + 16).sum(), |w| {
                            for (name, value) in &parts {
                                w.array(2).text(name).text(value);
                            }
                        })
                    }
                }
            }
            Op::PasskeyMatch => {
                expects(3)?;
                let (site, allowed) = (r.site()?, r.credentials()?);
                r.end()?;
                passkeys(vault, session, site, &allowed)
            }
            Op::PasskeySign => {
                expects(7)?;
                let (site, hash, allowed) = (r.site()?, r.hash()?, r.credentials()?);
                let (item, base, credential) = (ItemId(r.id()?), RevisionId(r.id()?), r.credential()?);
                r.end()?;
                let (current, p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                let k = p.passkeys.iter().find(|k| k.credential_id == credential && may_sign(k, site, &allowed)).ok_or(Code::NotFound)?;
                // Used, so its site has it: never again the answer to a lost one.
                guard(&self.fresh).forget(credential);
                let a = passkey::sign(k, site, &hash)?;
                reply(3, a.authenticator_data.len() + a.signature.len() + k.user_handle.len(), |w| {
                    w.bytes(&k.user_handle).bytes(&a.authenticator_data).bytes(&a.signature);
                })
            }
            Op::PasskeyPlan => {
                expects(7)?;
                let (now, site) = (r.u64()?, r.site()?);
                let wish = r.wish(site)?;
                r.end()?;
                passkey::check(&wish.asked())?;
                let (n, about) = match plan(vault, session, &wish.asked(), &guard(&self.fresh), now)? {
                    Plan::New => (0, None),
                    Plan::Again(id, revision, p, _) => (1, Some((id, revision, p))),
                    Plan::Excluded(id, revision, p) => (2, Some((id, revision, p))),
                };
                reply(2, 512, |w| {
                    w.u64(n).array(about.iter().len());
                    if let Some((id, revision, p)) = &about {
                        w.array(4).bytes(&id.0).bytes(&revision.0).text(&p.title).text(&p.username);
                    }
                })
            }
            Op::PasskeyCreate => {
                expects(8)?;
                let (now, site) = (r.u64()?, r.site()?);
                let wish = r.wish(site)?;
                let told = r.some(|r| {
                    r.tuple(2)?;
                    Ok((ItemId(r.id()?), RevisionId(r.id()?)))
                })?;
                r.end()?;
                let asked = wish.asked();
                passkey::check(&asked)?;
                let plan = plan(vault, session, &asked, &guard(&self.fresh), now)?; // on its own line, to let go of the lock
                let (credential, attestation) = match (plan, told) {
                    (Plan::Again(id, revision, p, at), Some(told)) if told == (id, revision) => {
                        (p.passkeys[at].credential_id.clone(), passkey::attest(&p.passkeys[at])?)
                    }
                    (Plan::New, None) => {
                        let made = passkey::create(&OsEntropy, &asked, [])?;
                        let credential = made.passkey.credential_id.clone();
                        // Always an item of its own: a page never gets to change one that the owner made.
                        let mut p = ItemPayload::new(ItemKind::Login, &passkey_title(vault, session, &asked)?);
                        p.username = asked.user_name.into();
                        p.passkeys = vec![made.passkey];
                        p.shelf.created = unix_time();
                        p.shelf.changed = p.shelf.created;
                        // On disk first. A site that knows a passkey we have lost would lock the owner out.
                        vault.put(session, RequestId(random(&OsEntropy)?), ItemId(random(&OsEntropy)?), None, &p)?;
                        guard(&self.fresh).made(&credential, now);
                        (credential, made.attestation_object)
                    }
                    // Not what the owner said yes to.
                    _ => return Err(Code::RevisionConflict),
                };
                reply(2, credential.len() + attestation.len(), |w| _ = w.bytes(&credential).bytes(&attestation))
            }
            Op::Add => {
                expects(4)?;
                let request = RequestId(r.id()?);
                let mut p = ItemPayload::new(kind(r.u64()?)?, "");
                change(&mut r, &mut p)?;
                r.end()?;
                // From the request, so a retry names the same item and is recognised as one.
                let item = ItemId(request.0);
                stamp(vault, session, item, &mut p)?;
                saved(item, vault.put(session, request, item, None, &p)?)
            }
            Op::Duplicate => {
                expects(5)?;
                let (request, from, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                let (current, mut p) = vault.read(session, from)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                if p.kind.is_hidden() {
                    return Err(Code::NotFound);
                }
                p.title = r.text(limits::SHORT_FIELD)?.into();
                r.end()?;
                p.passkeys.clear();
                p.rules.clear();
                let (tags, mut place) = (std::mem::take(&mut p.shelf.tags), std::mem::take(&mut p.shelf.place));
                // The way to have one of someone else as an own one.
                if vault_link::is_foreign(&place) {
                    place.clear();
                }
                p.shelf = Shelf::default();
                (p.shelf.tags, p.shelf.place) = (tags, place);
                let item = ItemId(request.0);
                stamp(vault, session, item, &mut p)?;
                saved(item, vault.put(session, request, item, None, &p)?)
            }
            Op::EmptyTrash => {
                expects(2)?;
                let before = r.u64()?;
                r.end()?;
                let mut gone = Vec::new();
                each_stored(vault, session, |id, revision, p| {
                    if p.shelf.trashed.is_some_and(|t| t < before) {
                        gone.push((id, revision));
                    }
                })?;
                files::leave(vault, session, &gone.iter().map(|(id, _)| *id).collect())?;
                for (id, revision) in &gone {
                    vault.delete(session, RequestId(random(&OsEntropy)?), *id, *revision)?;
                }
                reply(1, 16, |w| _ = w.u64(gone.len() as u64))
            }
            Op::KeepMade => {
                expects(3)?;
                let mut p = ItemPayload::new(ItemKind::Made, r.text(limits::SHORT_FIELD)?);
                p.secret = r.text(limits::ITEM_PLAIN)?.into();
                r.end()?;
                if p.secret.is_empty() {
                    return Err(Code::BadRequest);
                }
                let now = unix_time();
                p.shelf.created = now;
                let old = made(vault, session)?;
                // The same one again, as while the owner tries a page twice.
                let again = old.iter().filter(|m| *m.3.secret == *p.secret && m.3.title == p.title);
                let over = old.iter().enumerate().filter(|(i, m)| *i + 1 >= MADE || now.saturating_sub(m.2) > MADE_SECONDS).map(|(_, m)| m);
                let gone: HashMap<_, _> = again.chain(over).map(|m| (m.0, m.1)).collect();
                vault.put(session, RequestId(random(&OsEntropy)?), ItemId(random(&OsEntropy)?), None, &p)?;
                for (id, revision) in gone {
                    vault.delete(session, RequestId(random(&OsEntropy)?), id, revision)?;
                }
                reply(0, 8, |_| ())
            }
            Op::ListMade => {
                expects(1)?;
                r.end()?;
                let now = unix_time();
                let mut all = made(vault, session)?;
                all.retain(|m| now.saturating_sub(m.2) <= MADE_SECONDS);
                reply(all.len(), all.len() * 256, |w| {
                    for (id, revision, at, p) in &all {
                        w.array(4).bytes(&id.0).bytes(&revision.0).text(&p.title).u64(*at);
                    }
                })
            }
            Op::LeakPrefixes => {
                expects(1)?;
                r.end()?;
                let mut all = Vec::new();
                each_item(vault, session, |id, revision, p| {
                    if p.kind == ItemKind::Login && !p.secret.is_empty() {
                        all.push((id, revision, health::prefix(&p.secret)));
                    }
                })?;
                reply(all.len(), all.len() * 48, |w| {
                    for (id, revision, prefix) in &all {
                        w.array(3).bytes(&id.0).bytes(&revision.0).text(prefix);
                    }
                })
            }
            Op::LeakCount => {
                expects(4)?;
                let (item, base, answer) = (ItemId(r.id()?), RevisionId(r.id()?), r.text(health::ANSWER)?);
                r.end()?;
                let (current, p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                let times = health::times(&p.secret, answer)?;
                reply(1, 16, |w| _ = w.u64(times))
            }
            Op::Files => {
                expects(2)?;
                let item = ItemId(r.id()?);
                r.end()?;
                let all = files::of(vault, session, item)?;
                reply(all.len(), all.len() * (limits::SHORT_FIELD + 48), |w| {
                    for f in &all {
                        w.array(4).bytes(&f.file).text(&f.name).u64(f.size).u64(f.whole.into());
                    }
                })
            }
            Op::AddFile => {
                expects(6)?;
                let (file, item, base) = (r.id()?, ItemId(r.id()?), RevisionId(r.id()?));
                let (name, from) = (r.text(limits::SHORT_FIELD)?, path(&mut r)?);
                r.end()?;
                Theirs::may_change(&theirs, &vault.read(session, item)?.1.shelf.place)?;
                let (revision, anchored) = files::add(vault, session, file, item, base, name, &from)?;
                saved(item, Saved { revision, anchored })
            }
            Op::SaveFile => {
                expects(4)?;
                let (item, file, to) = (ItemId(r.id()?), r.id()?, path(&mut r)?);
                r.end()?;
                files::save(vault, session, item, file, &to)?;
                reply(0, 8, |_| {})
            }
            Op::RemoveFile => {
                expects(4)?;
                let (item, base, file) = (ItemId(r.id()?), RevisionId(r.id()?), r.id()?);
                r.end()?;
                let (current, p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                Theirs::may_change(&theirs, &p.shelf.place)?;
                confirmed(files::remove(vault, session, item, file)?)
            }
            Op::Edit => {
                expects(5)?;
                let (request, item, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                let (current, mut p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                if p.kind.is_hidden() {
                    return Err(Code::NotFound);
                }
                Theirs::may_change(&theirs, &p.shelf.place)?;
                let (before, now) = (Before::of(&p), unix_time());
                change(&mut r, &mut p)?;
                r.end()?;
                before.keep(&mut p, now);
                p.shelf.changed = now;
                // Never the reason why the new ones cannot be saved.
                p.make_room();
                while p.encode().is_err() && p.shelf.earlier.pop().is_some() {}
                // The owner allowed them for the item as it was.
                p.rules.clear();
                saved(item, vault.put(session, request, item, Some(base), &p)?)
            }
            Op::Shelves => {
                expects(1)?;
                r.end()?;
                shelves(vault, session)
            }
            Op::PasswordHint => {
                expects(1)?;
                r.end()?;
                let hint = vault.password_hint(session)?.map(PasswordHint::encode);
                reply(1, 32, |w| {
                    w.array(hint.iter().len());
                    if let Some(h) = &hint {
                        w.bytes(h);
                    }
                })
            }
            Op::Review => {
                expects(1)?;
                r.end()?;
                review(vault, session)
            }
            Op::Arrange => {
                expects(10)?;
                let (request, item, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                let (current, mut p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                (p.shelf.favorite, p.shelf.archived) = (r.flag()?, r.flag()?);
                p.shelf.tags = (0..r.array(limits::TAGS)?).map(|_| Ok(r.text(limits::SHORT_FIELD)?.into())).collect::<Outcome<_>>()?;
                if !r.flag()? {
                    p.shelf.earlier.clear();
                    p.shelf.replaced.clear();
                }
                // The time of the first move counts, or whoever changes a tag there would keep it from ever ending.
                let (was, place) = (p.shelf.trashed.is_some(), p.shelf.place.clone());
                p.shelf.trashed = if r.flag()? { p.shelf.trashed.or_else(|| Some(unix_time())) } else { None };
                p.shelf.place = r.text(limits::SHORT_FIELD)?.into();
                r.end()?;
                if p.kind.is_hidden() {
                    return Err(Code::NotFound);
                }
                if !p.shelf.is_valid() {
                    return Err(Code::BadRequest);
                }
                Theirs::may_move(&theirs, Some(item), &place, &p.shelf.place)?;
                // For everybody else it is gone while it is in the trash.
                if was != p.shelf.trashed.is_some() {
                    Theirs::may_change(&theirs, &place)?;
                }
                saved(item, vault.put(session, request, item, Some(base), &p)?)
            }
            Op::Vaults => {
                expects(1)?;
                r.end()?;
                vaults::list(vault, session)
            }
            Op::NameVault => {
                expects(3)?;
                let (which, name) = (r.some(|r| r.text(limits::SHORT_FIELD))?, r.text(limits::SHORT_FIELD)?);
                r.end()?;
                let which = vaults::name(vault, session, which, name)?;
                reply(1, limits::SHORT_FIELD, |w| _ = w.text(&which))
            }
            Op::DropVault => {
                expects(3)?;
                let (which, trash) = (r.text(limits::SHORT_FIELD)?, r.flag()?);
                r.end()?;
                Theirs::may_drop(&theirs, which)?;
                let moved = vaults::drop(vault, session, which, trash)?;
                reply(1, 16, |w| _ = w.u64(moved as u64))
            }
            Op::SshAnswer => {
                expects(3)?;
                let (now, message) = (r.u64()?, r.message()?);
                r.end()?;
                signing::answer(vault, session, &others, &self.uses, now, message)
            }
            Op::SetRule | Op::RemoveRule => {
                expects(5)?;
                let (request, item, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                let (current, mut p) = vault.read(session, item)?;
                if current != base {
                    return Err(Code::RevisionConflict);
                }
                if op == Op::SetRule {
                    if others.contains(&item) {
                        return Err(Code::SyncNotAllowed);
                    }
                    let (id, rule) = r.rule()?;
                    // The caller of a rule for HTTP knows it by its name alone.
                    if matches!(rule.allows, Allows::Http(_)) && http::named(vault, session, &[], &rule.name)?.iter().any(|(_, other)| Some(other.id) != id) {
                        return Err(Code::AlreadyExists);
                    }
                    signing::set_rule(&mut p, id, rule)?;
                } else {
                    let id = RuleId(r.id()?);
                    let at = p.rules.iter().position(|x| x.id == id).ok_or(Code::NotFound)?;
                    p.rules.remove(at);
                }
                r.end()?;
                saved(item, vault.put(session, request, item, Some(base), &p)?)
            }
            Op::MakeSshKey => {
                expects(3)?;
                let request = RequestId(r.id()?);
                let mut p = ItemPayload::new(ItemKind::SshKey, r.text(limits::SHORT_FIELD)?);
                r.end()?;
                p.secret = std::mem::take(&mut *vault_use::ssh::new_key(&OsEntropy)?);
                let item = ItemId(random(&OsEntropy)?);
                p.shelf.created = unix_time();
                p.shelf.changed = p.shelf.created;
                saved(item, vault.put(session, request, item, None, &p)?)
            }
            Op::HttpPrepare => {
                expects(7)?;
                let (now, name) = (r.u64()?, r.text(limits::SHORT_FIELD)?);
                let wanted = r.wanted_request()?;
                r.end()?;
                http::prepare(vault, session, &others, &self.uses, now, name, &wanted)
            }
            Op::Locate => {
                expects(2)?;
                let reference = r.text(limits::ITEM_PLAIN)?;
                r.end()?;
                locate(vault, session, reference, &others)
            }
            Op::Delete => {
                expects(4)?;
                let (request, item, base) = (RequestId(r.id()?), ItemId(r.id()?), RevisionId(r.id()?));
                r.end()?;
                if let Ok((current, p)) = vault.read(session, item)
                    && current == base
                {
                    Theirs::may_change(&theirs, &p.shelf.place)?;
                    files::leave(vault, session, &BTreeSet::from([item]))?;
                }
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
            Op::OwnPasskeyNew => {
                expects(2)?;
                let password = r.text(limits::PASSWORD)?;
                r.end()?;
                self.passkey = None;
                let new = vault.prepare_passkey(session, password.as_bytes())?;
                let salt = *new.salt();
                self.passkey = Some(new);
                reply(1, 64, |w| _ = w.bytes(&salt))
            }
            Op::OwnPasskeyKeep => {
                expects(3)?;
                let (credential, secret) = (r.anything()?, r.passkey_secret()?);
                r.end()?;
                let new = self.passkey.take().ok_or(Code::NotFound)?;
                let kept = vault.seal_for_passkey(session, &new, credential, &secret)?;
                reply(1, kept.len() + 16, |w| _ = w.bytes(&kept))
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
            Op::CommitImport => {
                expects(3)?;
                let request = RequestId(r.id()?);
                let chosen = (0..r.array(limits::ITEMS)?).map(|_| r.index()).collect::<Outcome<Vec<_>>>()?;
                r.end()?;
                let items = self.import.as_ref().ok_or(Code::NotFound)?;
                if chosen.is_empty() || !chosen.is_sorted_by(|a, b| a < b) {
                    return Err(Code::BadRequest);
                }
                let chosen = chosen.iter().map(|i| items.get(*i)).collect::<Option<Vec<_>>>().ok_or(Code::BadRequest)?;
                let chosen: Vec<_> = chosen.into_iter().flat_map(|(p, files)| std::iter::once(p).chain(files)).collect();
                let done = vault.add_all(session, request, &chosen)?;
                if done {
                    self.import = None; // until then a retry must find it, to be recognised as one
                }
                confirmed(done)
            }
            _ => Err(Code::BadRequest),
        }
    }

    /// A file alone is not believed when it says that it is from a trial version (see `try_load`).
    fn about_refused(&self, place: Option<PlaceId>, e: VaultError) -> Code {
        let says_so = |p| self.registry.checkpoint(p).load() == Err(VaultError::TrialFormat);
        if e == VaultError::TrialFormat && !place.is_some_and(says_so) { Code::IntegrityFailure } else { e.into() }
    }

    /// Lets go of a vault that was refused, so that its file can be read. One that works stays closed to this.
    fn release(&mut self) -> Outcome<()> {
        if self.vault.is_none() {
            self.load()?; // it may be closed only because the keychain could not answer
        }
        if self.vault.is_some() && !self.refused {
            return Err(Code::AlreadyExists);
        }
        self.forget();
        self.vault = None;
        Ok(())
    }
}

fn has_content(db: &Path) -> bool {
    std::fs::symlink_metadata(db).is_ok_and(|m| m.len() > 0)
}

/// The file that was chosen is at fault, not the vault. One from another version is not a damaged one.
fn about_backup(e: VaultError) -> Code {
    match e {
        VaultError::IntegrityFailure => Code::NotABackup,
        other => other.into(),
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
