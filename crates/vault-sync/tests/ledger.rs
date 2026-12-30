//! Two vaults that are kept the same through their ledgers.

use std::collections::BTreeMap;
use vault_crypto::{Entropy, OsEntropy};
use vault_sync::*;
use vault_types::{ItemId, VaultError, VaultId, limits::ITEM_PLAIN};
use zeroize::Zeroizing;

const RNG: &dyn Entropy = &OsEntropy;
const A: ItemId = ItemId([1; 16]);
const B: ItemId = ItemId([2; 16]);

#[derive(Clone)]
struct Vault {
    id: VaultId,
    sequence: u64,
    items: BTreeMap<ItemId, Vec<u8>>,
    damaged: Option<ItemId>,
}

impl Local for Vault {
    fn vault(&self) -> VaultId {
        self.id
    }
    fn sequence(&self) -> u64 {
        self.sequence
    }
    fn items(&self) -> Result<Vec<ItemId>, VaultError> {
        Ok(self.items.keys().copied().collect())
    }
    fn read(&self, item: ItemId) -> Result<Zeroizing<Vec<u8>>, VaultError> {
        if self.damaged == Some(item) { Err(VaultError::IntegrityFailure) } else { Ok(Zeroizing::new(self.items[&item].clone())) }
    }
}

struct Mac {
    vault: Vault,
    replica: Replica,
    ledger: Ledger,
    at: usize,
}

type Server = Vec<Vec<u8>>;

impl Mac {
    fn new(id: u8, replica: Replica) -> Self {
        let vault = Vault { id: VaultId([id; 16]), sequence: 1, items: BTreeMap::new(), damaged: None };
        Self { ledger: Ledger::new(&replica, vault.id), vault, replica, at: 0 }
    }
    fn set(&mut self, item: ItemId, content: Option<&str>) {
        self.save(item, content.map(|c| c.as_bytes().to_vec()));
    }
    fn save(&mut self, item: ItemId, content: Option<Vec<u8>>) {
        match content {
            Some(c) => self.vault.items.insert(item, c),
            None => self.vault.items.remove(&item),
        };
        self.vault.sequence += 1;
    }
    fn get(&self, item: ItemId) -> Option<&str> {
        self.vault.items.get(&item).map(|c| std::str::from_utf8(c).unwrap())
    }
    fn pull(&mut self, server: &Server) {
        for m in &server[self.at..] {
            self.replica.receive(m).unwrap();
        }
        self.at = server.len();
    }
    /// As after a restart: only what was stored is left.
    fn restart(&mut self) {
        self.ledger = Ledger::decode(&self.ledger.encode()).unwrap();
    }
    fn look(&mut self) -> Plan {
        self.ledger.look(&self.replica, &self.vault).unwrap()
    }
    /// Until there is nothing left to do. Returns the conflicts.
    fn sync(&mut self, server: &mut Server) -> Vec<ItemId> {
        loop {
            self.pull(server);
            self.restart();
            let plan = self.look();
            for (item, content) in &plan.bring {
                self.save(*item, content.as_ref().map(|c| c.to_vec()));
            }
            match self.ledger.next(RNG, &self.replica, &self.vault, &plan).unwrap() {
                Some(m) => server.push(m),
                None if plan.bring.is_empty() => return plan.conflicts,
                None => {}
            }
        }
    }
}

fn pair() -> (Server, Mac, Mac) {
    let (replica, mut server) = Replica::found(RNG, Device::generate(RNG).unwrap()).unwrap();
    let mut mac = Mac::new(1, replica);
    mac.pull(&server);
    let invitation = mac.replica.invite(RNG).unwrap();
    let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
    let (applicant, reply) = invitation.answer(RNG, &request).unwrap();
    let (replica, _) = joining.finish(&reply).unwrap();
    let mut list: Vec<_> = mac.replica.members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect();
    list.push((applicant.keys, Role::Write));
    server.extend(mac.replica.change(RNG, list, History::All).unwrap());
    let mut other = Mac::new(2, replica);
    mac.sync(&mut server);
    other.sync(&mut server);
    (server, mac, other)
}

#[test]
fn edits_new_items_and_deletions_go_both_ways() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("one"));
    mac.sync(&mut s);
    assert!(other.sync(&mut s).is_empty());
    assert_eq!(other.get(A), Some("one"));
    other.set(A, Some("two"));
    other.set(B, Some("new"));
    other.sync(&mut s);
    mac.sync(&mut s);
    assert_eq!((mac.get(A), mac.get(B)), (Some("two"), Some("new")));
    mac.set(A, None);
    mac.sync(&mut s);
    other.sync(&mut s);
    assert_eq!((other.get(A), other.get(B)), (None, Some("new")));
    // Nothing goes back and forth for ever.
    let quiet = s.len();
    mac.sync(&mut s);
    other.sync(&mut s);
    assert_eq!(s.len(), quiet);
}

#[test]
fn both_vaults_keep_their_own_until_the_owner_chooses() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("old"));
    mac.sync(&mut s);
    other.sync(&mut s);
    mac.set(A, Some("mac"));
    other.set(A, None);
    mac.sync(&mut s);
    assert_eq!(other.sync(&mut s), [A]);
    assert_eq!(mac.sync(&mut s), [A]);
    assert_eq!((mac.get(A), other.get(A)), (Some("mac"), None));

    let seen = other.replica.items().unwrap().find(|(i, _)| **i == A).unwrap().1.iter().map(|v| v.id).collect();
    let m = other.ledger.choose(RNG, &other.replica, Edit { item: A, replaces: seen, content: Some(b"chosen") }).unwrap();
    s.push(m);
    assert!(other.sync(&mut s).is_empty() && mac.sync(&mut s).is_empty());
    assert_eq!((mac.get(A), other.get(A)), (Some("chosen"), Some("chosen")));
}

#[test]
fn the_same_change_on_both_sides_is_no_conflict() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("same"));
    other.set(A, Some("same"));
    mac.sync(&mut s);
    let before = s.len();
    assert!(other.sync(&mut s).is_empty());
    assert_eq!(s.len(), before);
}

/// The two others changed it while this one was away.
#[test]
fn a_conflict_between_others_does_not_reach_the_vault() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("old"));
    mac.sync(&mut s);
    other.sync(&mut s);
    let old = other.replica.items().unwrap().next().unwrap().1[0].id;
    for content in ["x", "y"] {
        let m = other.replica.commit(RNG, &[Edit { item: A, replaces: vec![old], content: Some(content.as_bytes()) }]).unwrap();
        s.push(m);
        other.pull(&s);
    }
    assert_eq!(mac.sync(&mut s), [A]);
    assert_eq!(mac.get(A), Some("old"));
    // What the owner writes now is one of the two, and does not become a third.
    mac.set(A, Some("y"));
    let before = s.len();
    assert_eq!(mac.sync(&mut s), [A]);
    assert_eq!(s.len(), before);
}

#[test]
fn a_choice_waits_for_the_message_on_its_way() {
    let (mut s, mut mac, _) = pair();
    mac.set(A, Some("one"));
    let plan = mac.look();
    s.push(mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).unwrap().unwrap());
    let choice = || Edit { item: B, replaces: vec![], content: None };
    assert_eq!(mac.ledger.choose(RNG, &mac.replica, choice()).err(), Some(SyncError::NotAllowed));
    mac.pull(&s);
    assert!(mac.ledger.choose(RNG, &mac.replica, choice()).is_ok());
}

#[test]
fn a_message_from_before_a_restore_says_nothing_about_the_older_vault() {
    let (mut s, mut mac, mut other) = pair();
    let backup = mac.vault.clone();
    mac.set(A, Some("one"));
    let plan = mac.look();
    let m = mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).unwrap().unwrap();
    mac.vault = backup;
    mac.look();
    s.push(m);
    mac.sync(&mut s);
    other.sync(&mut s);
    assert_eq!((mac.get(A), other.get(A)), (Some("one"), Some("one")));
}

#[test]
fn a_message_without_an_answer_is_sent_again_as_it_was() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("one"));
    let plan = mac.look();
    let first = mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).unwrap().unwrap();
    // The program stops, and the owner goes on writing.
    mac.restart();
    mac.set(A, Some("two"));
    let plan = mac.look();
    assert_eq!(mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).unwrap(), Some(first.clone()));
    // It had arrived after all. The later edit replaces it, and is no conflict with it.
    s.push(first);
    assert!(mac.sync(&mut s).is_empty() && other.sync(&mut s).is_empty());
    assert_eq!(other.get(A), Some("two"));
}

#[test]
fn a_message_that_lost_its_place_is_made_again() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("mac"));
    let plan = mac.look();
    mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).unwrap().unwrap();
    other.set(B, Some("other"));
    other.sync(&mut s);
    mac.pull(&s);
    mac.ledger.withdraw(&mac.replica).unwrap();
    assert!(mac.sync(&mut s).is_empty() && other.sync(&mut s).is_empty());
    assert_eq!((mac.get(B), other.get(A)), (Some("other"), Some("mac")));
}

/// What an old backup lacks was not deleted by the owner, and what it has from before is not an edit.
#[test]
fn an_older_vault_deletes_nothing_elsewhere() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("old"));
    mac.sync(&mut s);
    let backup = mac.vault.clone();
    mac.set(A, Some("new"));
    mac.set(B, Some("later"));
    mac.sync(&mut s);
    for id in [mac.vault.id, VaultId([9; 16])] {
        mac.vault = Vault { id, ..backup.clone() };
        // A restored vault has another identity and may even count further.
        mac.vault.sequence += if id == backup.id { 0 } else { 100 };
        mac.sync(&mut s);
        other.sync(&mut s);
        assert_eq!((mac.get(B), other.get(B)), (Some("later"), Some("later")));
        assert!(mac.get(A) == Some("old") && other.replica.items().unwrap().any(|(i, v)| *i == A && v.len() > 1));
    }
}

#[test]
fn a_damaged_item_is_neither_sent_nor_taken_for_deleted() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("fine"));
    mac.sync(&mut s);
    mac.vault.damaged = Some(A);
    assert_eq!(mac.look().unreadable, [A]);
    mac.sync(&mut s);
    other.sync(&mut s);
    assert_eq!(other.get(A), Some("fine"));
}

#[test]
fn what_does_not_fit_in_one_message_goes_in_several() {
    let (mut s, mut mac, mut other) = pair();
    for n in 0..3 {
        mac.save(ItemId([n; 16]), Some(vec![b'x'; ITEM_PLAIN]));
    }
    mac.sync(&mut s);
    for n in 0..1100_u16 {
        let mut id = [7; 16];
        id[..2].copy_from_slice(&n.to_be_bytes());
        mac.save(ItemId(id), Some(n.to_string().into_bytes()));
    }
    mac.sync(&mut s);
    other.sync(&mut s);
    assert!(mac.vault.items == other.vault.items);
}

#[test]
fn a_ledger_belongs_to_one_group_and_a_later_one_is_not_read() {
    let (_, mut mac, _) = pair();
    let (stranger, _) = Replica::found(RNG, Device::generate(RNG).unwrap()).unwrap();
    assert_eq!(mac.ledger.look(&stranger, &mac.vault).err(), Some(SyncError::Refused));
    let mut bytes = mac.ledger.encode().to_vec();
    bytes[2] = 1;
    assert_eq!(Ledger::decode(&bytes).err(), Some(SyncError::Unsupported));
    assert_eq!(Ledger::decode(&bytes[..bytes.len() - 1]).err(), Some(SyncError::Unsupported));
}

/// Many devices, or one that writes the same again and again, can leave any number of equal versions.
#[test]
fn an_edit_over_very_many_equal_versions_is_no_conflict() {
    let (mut s, mut mac, mut other) = pair();
    for _ in 0..3 {
        let edits: Vec<_> = (0..50).map(|_| Edit { item: A, replaces: vec![], content: Some(b"same") }).collect();
        s.push(other.replica.commit(RNG, &edits).unwrap());
        other.pull(&s);
    }
    assert!(mac.sync(&mut s).is_empty());
    mac.set(A, Some("new"));
    assert!(mac.sync(&mut s).is_empty() && other.sync(&mut s).is_empty());
    assert_eq!((mac.get(A), other.get(A)), (Some("new"), Some("new")));
}

/// The owner went on between looking and sending, and then goes back to a backup from in between.
#[test]
fn what_was_sent_counts_as_seen() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("one"));
    let backup = mac.vault.clone();
    let plan = mac.look();
    mac.set(A, Some("two"));
    s.push(mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).unwrap().unwrap());
    mac.pull(&s);
    mac.vault = backup;
    assert_eq!(mac.sync(&mut s), [A]);
    other.sync(&mut s);
    assert_eq!(other.replica.items().unwrap().next().unwrap().1.len(), 2);
    // A plan is for the vault that was looked at.
    let plan = mac.look();
    mac.vault.id = VaultId([9; 16]);
    assert_eq!(mac.ledger.next(RNG, &mac.replica, &mac.vault, &plan).err(), Some(SyncError::Refused));
}
