//! Identifiers, limits and errors. No cryptography, no I/O.

pub mod format;

use core::fmt;

pub mod limits {
    pub const PASSWORD: usize = 1024;
    pub const BOOTSTRAP: usize = 64 * 1024;
    pub const SLOTS: usize = 8;
    pub const ITEM_PLAIN: usize = 1024 * 1024;
    pub const ITEM_ENVELOPE: usize = ITEM_PLAIN + 64 * 1024;
    pub const SHORT_FIELD: usize = 4 * 1024;
    pub const URLS: usize = 32;
    pub const FIELDS: usize = 128;
    pub const PASSKEYS: usize = 16;
    /// WebAuthn caps for a credential ID and a user handle.
    pub const CREDENTIAL_ID: usize = 1023;
    pub const USER_HANDLE: usize = 64;
    pub const RULES: usize = 16;
    pub const TAGS: usize = 32;
    /// In characters.
    pub const TAG_NAME: usize = 60;
    /// Vaults that the items are sorted into, beside the one that everybody has.
    pub const VAULTS: usize = 100;
    /// Passwords from before, for each item.
    pub const EARLIER: usize = 20;
    /// Other parts from before, for each item.
    pub const REPLACED: usize = 20;
    /// Bytes of a file in one item, and how many of those one file may take.
    pub const FILE_PIECE: usize = 512 << 10;
    pub const FILE_PIECES: usize = 64;
    /// One file. The format would take 32 MiB.
    pub const FILE: usize = 10 << 20;
    /// All files of a vault: each device keeps all of them, and sends them to every new one.
    pub const FILES: u64 = 50 << 20;
    /// In characters. The owner is shown the whole name before a rule counts, and longer ones are cut there.
    pub const RULE_NAME: usize = 60;
    pub const RULE_PER_HOUR: u64 = 1000;
    /// How long a rule lasts after the owner's yes, in seconds.
    pub const RULE_LIFE: u64 = 30 * 24 * 60 * 60;
    /// A request to the SSH agent. Those that we grant are far smaller.
    pub const SSH_MESSAGE: usize = 16 * 1024;
    /// Of a rule for HTTP. Short enough that the owner is shown all of it.
    pub const HTTP_HOST: usize = 100;
    pub const HTTP_PATH: usize = 100;
    pub const HTTP_HEADER_NAME: usize = 40;
    pub const HTTP_BODY: u64 = 1024 * 1024;
    pub const MANIFEST: usize = 16 * 1024 * 1024;
    pub const ITEMS: usize = 10_000;
    pub const RECEIPTS: usize = 256;
    pub const BACKUP: u64 = 2 * 1024 * 1024 * 1024;
}

macro_rules! ids {
    ($($(#[$doc:meta])* $name:ident),* $(,)?) => {$(
        $(#[$doc])*
        #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(pub [u8; 16]);
        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                self.0.iter().try_for_each(|b| write!(f, "{b:02x}"))
            }
        }
        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, concat!(stringify!($name), "({})"), self)
            }
        }
    )*};
}
ids!(
    OwnerId, VaultId, SlotId, ItemId, KeyId, RevisionId, CommitId, RequestId,
    /// Where a vault is stored on this Mac. Says nothing about which vault it is.
    PlaceId,
    /// Stays the same when a rule is changed, so that its uses go on being counted.
    RuleId,
);

impl PlaceId {
    /// Reads what `to_string` wrote, and nothing else.
    pub fn from_name(name: &str) -> Option<Self> {
        let mut id = [0; 16];
        if name.len() != 32 || !name.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) {
            return None;
        }
        for (i, to) in id.iter_mut().enumerate() {
            *to = u8::from_str_radix(&name[2 * i..2 * i + 2], 16).ok()?;
        }
        Some(Self(id))
    }
}

/// Digest of a complete stored envelope. A match proves reference, not origin or freshness.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
pub struct Digest(pub [u8; 32]);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct VaultIdentity {
    pub owner: OwnerId,
    pub vault: VaultId,
}

/// Every sealed value names exactly one purpose, bound into its authenticated context.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub enum Purpose {
    PasswordRootSlot = 1,
    RecoveryRootSlot = 2,
    ItemKeyWrap = 3,
    ContentKeyWrap = 4,
    ItemPayload = 5,
    ManifestKeyWrap = 6,
    ManifestPayload = 7,
    /// The keys kept for the next unlock with a device secret: on a Mac only in memory, on a phone on its disk.
    DeviceItemWrap = 8,
    DeviceManifestWrap = 9,
    /// The same keys, kept on this device's disk for whoever shows the owner's passkey.
    PasskeyItemWrap = 10,
    PasskeyManifestWrap = 11,
}

/// Stable codes only. Never carries a secret, a title, a URL or a path.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VaultError {
    /// Wrong password or damaged slot; the two cannot be told apart.
    UnlockFailed,
    RecoveryNotConfigured,
    /// The recovery code was mistyped: its built-in check does not match.
    CodeMistyped,
    /// Made by a later version, or asks for something this one does not know. Not damage: nothing may be
    /// dropped, repaired or written because of it.
    UnsupportedFormat,
    /// Made by a trial version, from before the format was fixed. It only ever held dummies.
    TrialFormat,
    IntegrityFailure,
    RevisionConflict,
    RollbackRejected,
    AnchorMissing,
    /// Saved, but the independent checkpoint is behind. Further writes wait.
    AnchorPending,
    /// A key replacement was announced but this is still the old vault. Reading works;
    /// writing waits until the owner repeats or cancels the replacement.
    RotationInterrupted,
    /// The new password already opens the old vault, so it would protect nothing.
    PasswordReused,
    NotCommitted,
    Indeterminate,
    ResourceLimit,
    SessionExpired,
    RequestIdReused,
    NotFound,
    AlreadyExists,
    Busy,
    RandomUnavailable,
    Storage,
    /// The keychain, or whatever holds the checkpoint, cannot answer now. Says nothing about the vault:
    /// it is neither missing nor damaged, and trying again later may work.
    CheckpointUnavailable,
}

impl fmt::Display for VaultError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self, f)
    }
}
impl std::error::Error for VaultError {}

pub type Result<T, E = VaultError> = core::result::Result<T, E>;
