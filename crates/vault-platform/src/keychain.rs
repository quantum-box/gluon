//! Notes in the data-protection keychain, where other programs of the same user cannot reach them.
//!
//! Apple promises nothing about power cuts here. A save that vanished later is caught by
//! `rules::require_successor`, which follows as many as `MAX_CATCH_UP`.

use crate::{Checkpoint, CheckpointStore, Registry};
use core_foundation::data::CFData;
use security_framework::access_control::{ProtectionMode, SecAccessControl};
use security_framework::base::Error;
use security_framework::item::{ItemClass, ItemSearchOptions, ItemUpdateOptions, ItemUpdateValue, update_item};
use security_framework::passwords::{PasswordOptions, generic_password, set_generic_password_options};
use vault_types::format::keychain::{CURRENT, SERVICE};
use vault_types::*;

/// `errSecItemNotFound`: the only answer that means there is no such note.
const NOT_FOUND: i32 = -25300;

/// The keychain calls, each with Apple's own error number. There is no way to delete a note.
pub trait Keychain: Clone + Send + 'static {
    fn read(&self, name: &str) -> Result<Vec<u8>, i32>;
    /// Changes a note that exists.
    fn update(&self, name: &str, note: &[u8]) -> Result<(), i32>;
    fn add(&self, name: &str, note: &[u8]) -> Result<(), i32>;
}

#[derive(Clone)]
pub struct SystemKeychain {
    group: String,
}

impl SystemKeychain {
    fn item(&self, name: &str) -> PasswordOptions {
        let mut item = PasswordOptions::new_generic_password(SERVICE, name);
        item.use_protected_keychain();
        item.set_access_group(&self.group);
        item.set_access_synchronized(Some(false));
        item
    }
}

impl Keychain for SystemKeychain {
    fn read(&self, name: &str) -> Result<Vec<u8>, i32> {
        generic_password(self.item(name)).map_err(Error::code)
    }

    fn update(&self, name: &str, note: &[u8]) -> Result<(), i32> {
        let mut item = ItemSearchOptions::new();
        item.class(ItemClass::generic_password());
        // Despite its name, this is what selects the data-protection keychain. An iPhone has no other.
        #[cfg(target_os = "macos")]
        item.ignore_legacy_keychains();
        item.service(SERVICE).account(name).access_group(&self.group).cloud_sync(Some(false));
        let mut change = ItemUpdateOptions::new();
        change.set_value(ItemUpdateValue::Data(CFData::from_buffer(note)));
        update_item(&item, &change).map_err(Error::code)
    }

    fn add(&self, name: &str, note: &[u8]) -> Result<(), i32> {
        // Readable while the screen is locked, but only on this device. No flags: nobody is asked.
        let access = SecAccessControl::create_with_protection(Some(ProtectionMode::AccessibleAfterFirstUnlockThisDeviceOnly), 0);
        let mut item = self.item(name);
        item.set_access_control(access.map_err(Error::code)?);
        set_generic_password_options(note, item).map_err(Error::code)
    }
}

#[derive(Clone)]
struct Notes<K>(K);

impl<K: Keychain> Notes<K> {
    fn load(&self, name: &str) -> Result<Option<Vec<u8>>> {
        match self.0.read(name) {
            Ok(note) => Ok(Some(note)),
            Err(NOT_FOUND) => Ok(None),
            Err(_) => Err(VaultError::CheckpointUnavailable),
        }
    }

    fn save(&self, name: &str, note: &[u8]) -> Result<()> {
        let saved = match self.0.update(name, note) {
            Err(NOT_FOUND) => self.0.add(name, note),
            other => other,
        };
        // Believed only once it can be read back.
        if saved.is_ok() && self.load(name)?.as_deref() == Some(note) { Ok(()) } else { Err(VaultError::CheckpointUnavailable) }
    }
}

/// One note for each vault, named after its place, and one that names the place in use.
/// The note of a vault that was never finished stays behind: harmless, and safer than being able to delete.
pub struct KeychainRegistry<K>(Notes<K>);

impl KeychainRegistry<SystemKeychain> {
    /// `group` must be an access group in this program's signature, or every answer is an error.
    pub fn new(group: &str) -> Self {
        Self::with(SystemKeychain { group: group.into() })
    }
}

impl<K: Keychain> KeychainRegistry<K> {
    pub fn with(keychain: K) -> Self {
        Self(Notes(keychain))
    }
}

impl<K: Keychain> Registry for KeychainRegistry<K> {
    fn current(&self) -> Result<Option<PlaceId>> {
        let Some(name) = self.0.load(CURRENT)? else { return Ok(None) };
        std::str::from_utf8(&name).ok().and_then(PlaceId::from_name).map(Some).ok_or(VaultError::IntegrityFailure)
    }

    fn set_current(&mut self, place: PlaceId) -> Result<()> {
        self.0.save(CURRENT, place.to_string().as_bytes())
    }

    fn checkpoint(&self, place: PlaceId) -> Box<dyn CheckpointStore + Send> {
        Box::new(KeychainCheckpoint { notes: self.0.clone(), place })
    }
}

struct KeychainCheckpoint<K> {
    notes: Notes<K>,
    place: PlaceId,
}

impl<K: Keychain> CheckpointStore for KeychainCheckpoint<K> {
    fn load(&self) -> Result<Option<Checkpoint>> {
        self.notes.load(&self.place.to_string())?.map(|note| Checkpoint::decode(&note)).transpose()
    }

    fn save(&mut self, checkpoint: &Checkpoint) -> Result<()> {
        self.notes.save(&self.place.to_string(), &checkpoint.encode())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex};

    #[derive(Clone, Default)]
    struct Memory(Arc<Mutex<State>>);

    /// `faults` are for the next calls, last one first: an error, or with 0 silently doing nothing.
    #[derive(Default)]
    struct State {
        notes: HashMap<String, Vec<u8>>,
        faults: Vec<Option<i32>>,
    }

    impl Memory {
        fn write(&self, name: &str, note: &[u8], add: bool) -> Result<(), i32> {
            let State { notes, faults } = &mut *self.0.lock().unwrap();
            match faults.pop().flatten() {
                Some(0) => Ok(()),
                Some(e) => Err(e),
                None if !add && !notes.contains_key(name) => Err(NOT_FOUND),
                None => {
                    notes.insert(name.into(), note.into());
                    Ok(())
                }
            }
        }
        /// Listed in the order of the calls.
        fn fail(&self, faults: &[Option<i32>]) {
            self.0.lock().unwrap().faults = faults.iter().rev().copied().collect();
        }
    }

    impl Keychain for Memory {
        fn read(&self, name: &str) -> Result<Vec<u8>, i32> {
            let State { notes, faults } = &mut *self.0.lock().unwrap();
            faults.pop().flatten().map_or(notes.get(name).cloned().ok_or(NOT_FOUND), Err)
        }
        fn update(&self, name: &str, note: &[u8]) -> Result<(), i32> {
            self.write(name, note, false)
        }
        fn add(&self, name: &str, note: &[u8]) -> Result<(), i32> {
            self.write(name, note, true)
        }
    }

    const PLACE: PlaceId = PlaceId([7; 16]);
    const DOWN: VaultError = VaultError::CheckpointUnavailable;

    fn note(n: u8) -> Checkpoint {
        let identity = VaultIdentity { owner: OwnerId([n; 16]), vault: VaultId([n; 16]) };
        let next = Some(crate::Successor { identity, head: Digest([n + 1; 32]) });
        Checkpoint { identity, head: Digest([n; 32]), established: true, next }
    }

    #[test]
    fn notes_come_back_as_they_were_saved() {
        let keychain = Memory::default();
        let mut registry = KeychainRegistry::with(keychain.clone());
        let mut store = registry.checkpoint(PLACE);
        assert_eq!((registry.current(), store.load()), (Ok(None), Ok(None)));
        registry.set_current(PLACE).unwrap();
        store.save(&note(1)).unwrap();
        store.save(&note(2)).unwrap();
        assert_eq!((registry.current(), store.load()), (Ok(Some(PLACE)), Ok(Some(note(2)))));
        assert_eq!(registry.checkpoint(PlaceId([8; 16])).load(), Ok(None), "each place has its own");
        assert_eq!(keychain.0.lock().unwrap().notes.len(), 2);
    }

    /// Written out, because a changed name fails no other test: it would only lose the notes that exist.
    #[test]
    fn notes_keep_their_names() {
        assert_eq!((SERVICE, CURRENT), ("gluon-checkpoint", "current"));
        let keychain = Memory::default();
        let mut registry = KeychainRegistry::with(keychain.clone());
        registry.set_current(PlaceId([0xa7; 16])).unwrap();
        registry.checkpoint(PlaceId([0xa7; 16])).save(&note(1)).unwrap();
        let State { notes, .. } = &*keychain.0.lock().unwrap();
        let place = "a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7";
        assert_eq!(notes.len(), 2);
        assert_eq!(notes["current"], place.as_bytes());
        assert_eq!(notes[place], note(1).encode());
    }

    #[test]
    fn only_not_found_means_missing() {
        // Not available, no access for this group, no user interaction, authentication failed,
        // cannot decode, missing entitlement, disk, parameter, and an unknown one.
        for e in [-25291, -25243, -25308, -25293, -26275, -34018, -36, -50, 1] {
            let keychain = Memory::default();
            let mut registry = KeychainRegistry::with(keychain.clone());
            let mut store = registry.checkpoint(PLACE);
            store.save(&note(1)).unwrap();
            registry.set_current(PLACE).unwrap();
            keychain.fail(&[Some(e), Some(e)]);
            assert_eq!((registry.current(), store.load()), (Err(DOWN), Err(DOWN)), "{e}");
            keychain.fail(&[Some(e)]);
            assert_eq!(store.save(&note(2)), Err(DOWN), "{e}");
            assert_eq!(store.load(), Ok(Some(note(1))));
            keychain.fail(&[Some(NOT_FOUND), Some(e)]);
            assert_eq!(store.save(&note(2)), Err(DOWN), "{e}");
            keychain.fail(&[None, Some(e)]);
            assert_eq!(store.save(&note(2)), Err(DOWN), "{e}: saved, but nobody could read it");
        }
    }

    #[test]
    fn a_save_that_did_nothing_is_noticed() {
        let keychain = Memory::default();
        let mut registry = KeychainRegistry::with(keychain.clone());
        let mut store = registry.checkpoint(PLACE);
        for faults in [&[Some(0)][..], &[None, Some(0)]] {
            keychain.fail(faults);
            assert_eq!(store.save(&note(1)), Err(DOWN), "a new one");
            keychain.fail(faults);
            assert_eq!(registry.set_current(PLACE), Err(DOWN), "a new one");
        }
        store.save(&note(1)).unwrap();
        keychain.fail(&[Some(0)]);
        assert_eq!(store.save(&note(2)), Err(DOWN), "over another");
    }

    #[test]
    fn a_damaged_note_is_neither_missing_nor_unavailable() {
        let keychain = Memory::default();
        let registry = KeychainRegistry::with(keychain.clone());
        for name in [CURRENT, &PLACE.to_string()] {
            for damaged in [&[][..], &[0xff; 32], &[0; 300]] {
                keychain.add(name, damaged).unwrap();
                let read = if name == CURRENT { registry.current().map(|_| ()) } else { registry.checkpoint(PLACE).load().map(|_| ()) };
                assert!(!matches!(read, Ok(()) | Err(DOWN)), "{name} {damaged:?}");
            }
        }
    }
}
