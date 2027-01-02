//! The numbers that tell one version of stored data from another, and the labels and names around it.
//!
//! The rest of the format is where it is written: field numbers, the numbers of kinds and purposes, and the
//! order of `Http::METHODS` in `vault-format`, the uses of keys in `vault-crypto`, the note in `vault-platform`.
//! All of that is just as fixed.
//!
//! **Fixed for ever.** Vaults, backups and recovery codes made with these must stay readable by every later
//! version, so nothing here is changed: a later version adds a number and keeps reading the old ones. The
//! files in `vectors/v1` to `v6`, and tests with bytes written out for what those files do not hold, fail if it happens
//! by accident. How a change is made, and what an older program does with it, is in
//! docs/adr/0005-lasting-format.md.

/// The layout of every envelope and note, and the meaning of the labels below. Each one is a map whose
/// field 0 is this number, whatever else a later version changes, so that any program can tell that
/// something is newer than itself. 0 was used by trial versions, whose data was never real.
pub const FORMAT_VERSION: u64 = 1;

/// Argon2id / HKDF-SHA256 / XChaCha20-Poly1305 with an HMAC-SHA256 context commitment.
/// Another suite gets another number. There is no fallback.
pub const SUITE_ID: u64 = 1;

/// The only settings of Argon2id so far: m = 65536 KiB, t = 3, p = 4.
pub const KDF_ARGON2ID: u64 = 1;

/// What the encrypted contents may hold. An item is written with the lowest number that has a place for
/// everything in it, and the list of items with the highest number that any item ever needed. An older
/// program reads the list first, so it stops there, before it can lose or change anything.
pub const SCHEMA: u64 = 6;

/// Where every vault starts. 2 added what an owner arranges, and passwords from before (`Shelf`). 3 added the
/// end of a rule, and 4 cards and addresses. 5 added the trash, spaces, dates, what other parts of an item were
/// before, files, and passwords that were made but not saved. 6 added the names of vaults.
pub const FIRST_SCHEMA: u64 = 1;

/// The tables of the database. 1 and 2 were trial versions.
pub const STORE_SCHEMA: i64 = 3;

/// Written in front of a recovery code, so that a later kind of code can be told apart.
pub const CODE_PREFIX: &str = "VLT1";

/// Where the notes are in the keychain. Under another name every vault would seem to have lost its note.
pub mod keychain {
    pub const SERVICE: &str = "gluon-checkpoint";
    /// The account of the note that names the vault in use. The others are named after their vault's place.
    pub const CURRENT: &str = "current";
}

/// Each use of a key or a hash has a label of its own. `apple/check.sh` looks for `vlt-v1-` to find every
/// program that can open a vault.
pub mod label {
    pub const CONTEXT: &str = "vlt-v1-context";
    pub const DERIVE: &str = "vlt-v1-derive";
    pub const DIGEST: &str = "vlt-v1-digest";
    pub const HKDF_SALT: &[u8] = b"vlt-v1-hkdf-sha256";
    pub const SEAL_SALT: &[u8] = b"vlt-v1-seal";
    pub const RECOVERY_CODE: &[u8] = b"vlt-v1-recovery-code";
}

use crate::{Result, VaultError};

/// For the first field of an envelope or a note.
pub fn check_version(found: u64) -> Result<()> {
    match found {
        FORMAT_VERSION => Ok(()),
        0 => Err(VaultError::TrialFormat),
        _ => Err(VaultError::UnsupportedFormat),
    }
}
