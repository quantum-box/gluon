//! Attempts to misuse the owner's own passkey and the box beside the vault. Every secret here is a dummy.

use std::path::PathBuf;
use vault_crypto::{Key, OsEntropy, PasskeySecret, random};
use vault_format::{ItemKind, ItemPayload, PasskeyKeys};
use vault_platform::{CheckpointStore, FileCheckpoint};
use vault_protocol::{Credential, Session, create};
use vault_store::Store;
use vault_types::*;

type Vault = vault_protocol::Vault<Store, FileCheckpoint>;

const PASSWORD: &[u8] = b"dummy master password";
const OTHER: &[u8] = b"another dummy password";
const BY_PASSWORD: Credential<'static> = Credential::Password(PASSWORD);
const ID: &[u8] = b"dummy credential";

struct Bed(tempfile::TempDir);

impl Bed {
    fn new() -> Self {
        let bed = Self(tempfile::tempdir().unwrap());
        create(&bed.db(), &mut bed.note(), PASSWORD, &OsEntropy).unwrap();
        bed
    }
    fn db(&self) -> PathBuf {
        self.0.path().join("vault.db")
    }
    fn note(&self) -> FileCheckpoint {
        FileCheckpoint::new(self.0.path().join("checkpoint"))
    }
    fn load(&self) -> Vault {
        Vault::load(&self.db(), self.note(), Box::new(OsEntropy)).unwrap()
    }
}

fn err<T>(r: Result<T>) -> VaultError {
    r.err().expect("must be refused")
}

/// What the owner's passkey makes of the salt. Here the salt itself stands for it.
fn answer(salt: &[u8; 32]) -> Key<PasskeySecret> {
    Key::from_bytes(&salt.map(|b| b ^ 0x5a)).unwrap()
}

fn added(v: &Vault, s: &Session) -> (Vec<u8>, Key<PasskeySecret>) {
    let new = v.prepare_passkey(s, PASSWORD).unwrap();
    let secret = answer(new.salt());
    (v.seal_for_passkey(s, &new, ID, &secret).unwrap(), secret)
}

fn open(v: &mut Vault, kept: &[u8], secret: &Key<PasskeySecret>) -> Result<Session> {
    let result = v.open_by_passkey(kept, secret)?;
    v.finish_unlock(result)
}

#[test]
fn it_opens_after_a_restart_and_sees_later_changes() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let (kept, secret) = added(&v, &s);
    let (item, mut p) = (ItemId(random(&OsEntropy).unwrap()), ItemPayload::new(ItemKind::Login, "dummy title"));
    p.secret = "dummy".into();
    v.put(&s, RequestId(random(&OsEntropy).unwrap()), item, None, &p).unwrap();
    drop(v);
    let mut v = bed.load();
    let (credential, salt) = v.passkey_wanted(&kept).unwrap();
    assert_eq!(credential, ID);
    let s = open(&mut v, &kept, &answer(&salt)).unwrap();
    assert_eq!(v.read(&s, item).unwrap().1.secret.as_str(), "dummy");
    assert_eq!(err(open(&mut v, &kept, &Key::generate(&OsEntropy).unwrap())), VaultError::UnlockFailed);
    open(&mut v, &kept, &secret).unwrap();
}

#[test]
fn only_the_password_adds_one_and_only_while_the_vault_stays_open() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert_eq!(err(v.prepare_passkey(&s, OTHER)), VaultError::UnlockFailed);
    let new = v.prepare_passkey(&s, PASSWORD).unwrap();
    let secret = answer(new.salt());
    assert_eq!(err(v.seal_for_passkey(&s, &new, &[], &secret)), VaultError::ResourceLimit);
    assert_eq!(err(v.seal_for_passkey(&s, &new, &[0; PasskeyKeys::CREDENTIAL + 1], &secret)), VaultError::ResourceLimit);
    let longest = v.seal_for_passkey(&s, &new, &[1; PasskeyKeys::CREDENTIAL], &secret).unwrap();
    assert!(longest.len() <= PasskeyKeys::MAX);
    v.lock().unwrap();
    assert_eq!(err(v.seal_for_passkey(&s, &new, ID, &secret)), VaultError::SessionExpired);
    let s = v.unlock(BY_PASSWORD).unwrap();
    assert_eq!(err(v.seal_for_passkey(&s, &new, ID, &secret)), VaultError::SessionExpired, "from before the lock");
}

#[test]
fn it_grants_no_new_way_in() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let (kept, secret) = added(&v, &s);
    let s = open(&mut v, &kept, &secret).unwrap();
    let wrong = Credential::Password(OTHER);
    assert_eq!(err(v.prepare_recovery(&s, wrong)), VaultError::UnlockFailed);
    assert_eq!(err(v.prepare_rotation(&s, wrong)), VaultError::UnlockFailed);
    assert_eq!(err(v.backup(&s, &bed.0.path().join("b"), wrong)), VaultError::UnlockFailed);
    assert_eq!(err(v.prepare_passkey(&s, OTHER)), VaultError::UnlockFailed);
}

/// Nobody who can write to the disk can make one box out of two, or have the passkey asked for something else.
#[test]
fn no_part_of_a_box_fits_another() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let ((a, secret), (b, _)) = (added(&v, &s), added(&v, &s));
    let read = |b: &[u8]| PasskeyKeys::decode(b).unwrap();
    let changes: [fn(&mut PasskeyKeys, PasskeyKeys); 5] = [
        |k, o| k.salt = o.salt,
        |k, _| k.credential.push(0),
        |k, o| k.items = o.items,
        |k, o| k.manifest = o.manifest,
        |k, _| std::mem::swap(&mut k.items, &mut k.manifest),
    ];
    for (n, change) in changes.iter().enumerate() {
        let mut mixed = read(&a);
        change(&mut mixed, read(&b));
        assert_eq!(err(open(&mut v, &mixed.encode(), &secret)), VaultError::UnlockFailed, "{n}");
    }
    open(&mut v, &a, &secret).unwrap();
}

/// A new recovery code leaves the keys as they are, so the passkey stays. New keys end it.
#[test]
fn new_keys_end_it_and_a_new_recovery_code_does_not() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let (kept, secret) = added(&v, &s);
    let (new, code) = v.prepare_recovery(&s, BY_PASSWORD).unwrap();
    assert!(v.confirm_recovery(&s, &new, &Key::from_code(&code).unwrap()).unwrap());
    let s = open(&mut v, &kept, &secret).unwrap();
    let (new, code) = v.prepare_rotation(&s, BY_PASSWORD).unwrap();
    assert!(v.rotate(&s, new, &Key::from_code(&code).unwrap(), OTHER).unwrap());
    assert_eq!(err(v.passkey_wanted(&kept)), VaultError::NotFound);
    assert_eq!(err(open(&mut v, &kept, &secret)), VaultError::UnlockFailed);
}

/// The passkey skips the password, not the comparison with the checkpoint.
#[test]
fn it_still_checks_the_checkpoint() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let (kept, secret) = added(&v, &s);
    let mut note = bed.note().load().unwrap().unwrap();
    note.head = Digest(random(&OsEntropy).unwrap());
    bed.note().save(&note).unwrap();
    assert_eq!(err(open(&mut v, &kept, &secret)), VaultError::RollbackRejected);
}

#[test]
fn what_was_known_of_the_password_stays_known() {
    let bed = Bed::new();
    let mut v = bed.load();
    let s = v.unlock(BY_PASSWORD).unwrap();
    let (kept, secret) = added(&v, &s);
    let s = open(&mut v, &kept, &secret).unwrap();
    assert!(v.password_hint(&s).unwrap().is_some());
}
