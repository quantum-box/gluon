//! Whole vaults that several people have. As `share.rs`, every secret is a dummy.

mod common;
mod desk;

use common::*;
use desk::*;
use vault_format::ItemKind;
use vault_link::*;
use vault_sync::*;
use vault_types::*;

const TEAM: &str = "team";
const C: ItemId = ItemId([3; 16]);

impl Desk {
    fn put(&mut self, item: ItemId, secret: &str, place: &str) {
        let mut p = login(secret);
        p.shelf.place = place.into();
        self.mac.set(item, &p);
    }
    fn change(&mut self, item: ItemId, secret: &str) {
        let mut p = self.mac.vault.read(&self.mac.s, item).unwrap().1;
        p.secret = secret.into();
        self.mac.set(item, &p);
    }
    fn delete(&mut self, item: ItemId, request: u8) {
        let base = self.mac.vault.revision(&self.mac.s, item).unwrap();
        self.mac.vault.delete(&self.mac.s, RequestId([request; 16]), item, base).unwrap();
    }
    fn name(&mut self, place: &str, name: &str) {
        self.mac.set(vault_record(place), &vault_name(place, name));
    }
    fn share_vault(&mut self, with: Digest, role: Role) -> Digest {
        self.sharing.share_vault(self.mac.link.as_ref().unwrap(), &self.mac.vault, &self.mac.s, RNG, TEAM, with, role, false).unwrap()
    }
    fn got_vaults(&self) -> Vec<SharedVault> {
        self.sharing.vaults(self.own()).unwrap().1
    }
    /// What is in a vault, by what it says.
    fn inside(&self, place: &str) -> Vec<(String, ItemId)> {
        let mut all: Vec<_> = self.mac.vault.items(&self.mac.s).unwrap().into_iter().map(|i| (i, self.mac.vault.read(&self.mac.s, i).unwrap().1))
            .filter(|(_, p)| p.shelf.place == place && p.shelf.trashed.is_none() && !p.kind.is_hidden())
            .map(|(i, p)| (p.secret.clone(), i))
            .collect();
        all.sort();
        all
    }
    fn says(&self, place: &str) -> Vec<String> {
        self.inside(place).into_iter().map(|i| i.0).collect()
    }
    fn called(&self, place: &str) -> Option<String> {
        let record = self.mac.vault.read(&self.mac.s, vault_record(place)).ok()?.1;
        assert!(record.kind == ItemKind::Vault && record.username == place);
        Some(record.title.clone())
    }
    fn of(&self, place: &str, secret: &str) -> ItemId {
        self.inside(place).into_iter().find(|i| i.0 == secret).unwrap().1
    }
}

/// A has two items in a vault that B has too, and one somewhere else.
fn team(role: Role) -> (Servers, Desk, Desk, Digest, Digest, String) {
    let mut servers = Servers::default();
    let (mut a, mut b) = (Desk::first(), Desk::first());
    a.name(TEAM, "Team");
    a.put(A, "one", TEAM);
    a.put(B, "two", TEAM);
    a.put(C, "private", "");
    b.put(B, "of b", TEAM);
    let (contact, _) = meet(&mut a, &mut b);
    settle(&mut servers, &mut [&mut a, &mut b]);
    let group = a.share_vault(contact, role);
    settle(&mut servers, &mut [&mut a, &mut b]);
    let place = b.got_vaults()[0].place.clone();
    (servers, a, b, contact, group, place)
}

#[test]
fn all_that_is_in_it_reaches_the_other_person_and_nothing_else() {
    let (_, a, b, contact, group, place) = team(Role::Read);
    assert_eq!(b.says(&place), ["one", "two"]);
    assert_eq!(b.called(&place).as_deref(), Some("Team"));
    assert!(is_foreign(&place) && !is_foreign(TEAM) && !is_foreign("@team"));
    assert_eq!(b.got_vaults(), [SharedVault { place: place.clone(), group, contact, role: Some(Role::Read), programs: false }]);
    assert_eq!(b.says(TEAM), ["of b"], "a vault of the same name is another one");
    assert_eq!(b.mac.vault.items(&b.mac.s).unwrap().len(), 4);
    // A whole vault is not among the items that are shared one by one.
    assert!(a.sharing.shared(a.own()).unwrap().is_empty() && b.received().is_empty());
    assert_eq!(a.sharing.vaults(a.own()).unwrap().0[0].place, TEAM);
    assert_eq!(a.mac.vault.items(&a.mac.s).unwrap().len(), 4);
}

#[test]
fn both_add_change_and_remove_and_it_gets_to_the_other_one() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    a.put(ItemId([7; 16]), "later", TEAM);
    b.put(ItemId([8; 16]), "from b", &place);
    let one = b.of(&place, "one");
    b.change(one, "one by b");
    settle(&mut servers, &mut [&mut a, &mut b]);
    let all = ["from b", "later", "one by b", "two"];
    assert_eq!((a.says(TEAM), b.says(&place)), (all.map(String::from).to_vec(), all.map(String::from).to_vec()));
    assert_eq!(a.mac.secret(A).as_deref(), Some("one by b"));

    // Moved out of it, it is gone for the other one. What came from B too: then it is the owner's alone.
    a.put(A, "one by b", "");
    let from_b = a.of(TEAM, "from b");
    a.change(from_b, "changed by a");
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.says(&place), ["changed by a", "later", "two"]);
    assert_eq!(b.mac.secret(ItemId([8; 16])).as_deref(), Some("changed by a"), "it still is the same item there");

    // What B deletes goes to the trash of its owner, and can come back from there.
    let two = b.of(&place, "two");
    b.delete(two, 8);
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!((a.says(TEAM).len(), b.says(&place).len()), (2, 2));
    let mut p = a.mac.vault.read(&a.mac.s, B).unwrap().1;
    assert!(p.secret == "two" && p.shelf.trashed.take().is_some());
    a.mac.set(B, &p);
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(b.says(&place), ["changed by a", "later", "two"]);
}

#[test]
fn only_its_owner_names_it() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    a.name(TEAM, "New name");
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.called(&place).as_deref(), Some("New name"));
    b.name(&place, "By b");
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(a.called(TEAM).as_deref(), Some("New name"));
}

#[test]
fn what_a_reader_changes_goes_nowhere() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Read);
    let one = b.of(&place, "one");
    b.change(one, "only here");
    b.put(ItemId([8; 16]), "from b", &place);
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(a.says(TEAM), ["one", "two"]);
    let kept = b.round(&mut servers).kept;
    assert!(kept.contains(&one));
    b.sharing.follow(&mut b.mac.vault, &b.mac.s, one).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.mac.secret(one).as_deref(), Some("one"));
}

#[test]
fn every_device_has_it_once_and_each_keeps_the_names_of_its_owner() {
    let (mut servers, mut a, mut b, _, group, place) = team(Role::Write);
    let (mut a2, mut b2) = (a.add(&mut servers), b.add(&mut servers));
    let mut c = Desk::first();
    let (with_c, _) = meet(&mut a, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut a2, &mut b2, &mut c]);
    assert_eq!(a.share_vault(with_c, Role::Write), group, "one vault is one group");
    settle(&mut servers, &mut [&mut a, &mut b, &mut a2, &mut b2, &mut c]);
    b2.put(ItemId([8; 16]), "from b2", &place);
    let two = c.of(&place, "two");
    c.change(two, "two by c");
    a2.put(ItemId([9; 16]), "from a2", TEAM);
    settle(&mut servers, &mut [&mut b2, &mut c, &mut a2, &mut b, &mut a]);
    let all = ["from a2", "from b2", "one", "two by c"];
    for (d, place) in [(&a, TEAM), (&a2, TEAM), (&b, &place), (&b2, &place), (&c, &place)] {
        assert_eq!(d.says(place), all);
    }
    assert_eq!((a2.mac.secret(B).as_deref(), b.mac.secret(ItemId([8; 16])).as_deref()), (Some("two by c"), Some("from b2")));
    for d in [&mut a, &mut a2, &mut b, &mut b2, &mut c] {
        let told = d.round(&mut servers);
        assert!(told.conflicts.is_empty() && told.unusable.is_empty() && told.kept.is_empty());
    }
    // C does not learn of B's devices more than that they are there, and nobody has the private one.
    assert!([&b, &b2, &c].iter().all(|d| !d.says("").contains(&"private".into())));
}

/// A change of someone else may be on another device of the owner before the item itself is. It must not become a second one.
#[test]
fn what_an_own_device_made_waits_for_that_one() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    let mut a2 = a.add(&mut servers);
    settle(&mut servers, &mut [&mut a, &mut b, &mut a2]);
    let own = hex(&a.own().replica().group());
    a.put(ItemId([9; 16]), "new", TEAM);
    settle(&mut servers, &mut [&mut a, &mut b]);
    let new = b.of(&place, "new");
    b.change(new, "new by b");
    settle(&mut servers, &mut [&mut b]);
    // The server of the own devices is slower than the other one.
    let whole = std::mem::take(&mut servers.0.get_mut(&own).unwrap().messages);
    servers.0.get_mut(&own).unwrap().messages = whole[..whole.len() - 1].to_vec();
    for _ in 0..3 {
        a2.round_without_sending(&mut servers);
    }
    assert_eq!(a2.says(TEAM), ["one", "two"]);
    servers.0.get_mut(&own).unwrap().messages = whole;
    settle(&mut servers, &mut [&mut a2, &mut a, &mut b]);
    for d in [&a, &a2] {
        assert_eq!(d.says(TEAM), ["new by b", "one", "two"]);
    }
    assert_eq!(a2.mac.secret(ItemId([9; 16])).as_deref(), Some("new by b"));
}

#[test]
fn both_versions_of_one_item_stay_and_the_others_go_on() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    let one = b.of(&place, "one");
    a.change(A, "by a");
    b.change(one, "by b");
    a.change(B, "two by a");
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!((a.round(&mut servers).conflicts, b.round(&mut servers).conflicts), (vec![A], vec![one]));
    assert_eq!(b.says(&place), ["by b", "two by a"]);
    let seen: Vec<_> = b.sharing.choices(&b.mac.vault, &b.mac.s, one).unwrap().iter().map(|c| c.id).collect();
    assert_eq!(seen.len(), 2);
    b.sharing.choose(&mut b.mac.vault, &b.mac.s, RNG, one, &seen, None).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(a.says(TEAM), ["by b", "two by a"]);
    assert!(a.round(&mut servers).conflicts.is_empty());
}

#[test]
fn taken_back_it_stays_as_it_was_and_changes_no_more() {
    let (mut servers, mut a, mut b, contact, group, place) = team(Role::Write);
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    a.change(A, "after");
    b.put(ItemId([8; 16]), "from b", &place);
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!((a.says(TEAM), b.says(&place)), (vec!["after".into(), "two".into()], vec!["from b".into(), "one".into(), "two".into()]));
    assert!(b.got_vaults().is_empty() && a.sharing.vaults(a.own()).unwrap().0.is_empty());
}

#[test]
fn someone_taken_out_gets_nothing_new_and_the_others_go_on() {
    let (mut servers, mut a, mut b, contact, group, place) = team(Role::Write);
    let mut c = Desk::first();
    let (with_c, _) = meet(&mut a, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    a.share_vault(with_c, Role::Write);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    c.put(ItemId([8; 16]), "from c", &place);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!(a.says(TEAM), ["from c", "one", "two"]);
    assert_eq!(b.says(&place), ["one", "two"]);
}

#[test]
fn deleted_by_its_owner_it_is_gone_for_all() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    for (n, item) in [A, B, vault_record(TEAM)].into_iter().enumerate() {
        a.delete(item, 20 + n as u8);
    }
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert!(b.says(&place).is_empty() && b.called(&place).is_none());
    assert!(b.got_vaults().is_empty() && a.sharing.vaults(a.own()).unwrap().0.is_empty());
    assert_eq!(b.says(TEAM), ["of b"]);
}

#[test]
fn what_someone_else_shares_is_not_passed_on() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    let mut c = Desk::first();
    let (with_c, _) = meet(&mut b, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    let one = b.of(&place, "one");
    let own = b.mac.link.as_ref().unwrap();
    for place in [&*place, "", "unnamed"] {
        assert!(b.sharing.share_vault(own, &b.mac.vault, &b.mac.s, RNG, place, with_c, Role::Read, false).is_err());
    }
    assert!(b.sharing.share(own, &b.mac.vault, &b.mac.s, RNG, one, with_c, Role::Read, false).is_err());
}

/// Also when it was put into an own vault that others have.
#[test]
fn one_item_of_someone_else_is_not_passed_on_with_a_vault() {
    let mut servers = Servers::default();
    let (mut a, mut b, mut c) = (Desk::first(), Desk::first(), Desk::first());
    a.put(A, "of a", "");
    b.name(TEAM, "Team");
    b.put(B, "of b", TEAM);
    let (with_b, _) = meet(&mut a, &mut b);
    let (with_c, _) = meet(&mut b, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    a.share(A, with_b, Role::Write);
    b.share_vault(with_c, Role::Write);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    let item = b.received()[0].item;
    b.put(item, "of a", TEAM);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!(b.says(TEAM), ["of a", "of b"]);
    assert_eq!(c.says(&c.got_vaults()[0].place), ["of b"]);
}

/// Names in the group that are of use to nobody: an item of B must not be replaced by what A, or C, calls the same.
#[test]
fn nobody_can_reach_an_item_outside_of_it() {
    let (mut servers, mut a, mut b, _, group, place) = team(Role::Write);
    let before = b.mac.secret(B);
    let victim = b.of(&place, "one");
    // B takes one out: A still writes to it under the name that B keeps it by.
    let mut p = b.mac.vault.read(&b.mac.s, victim).unwrap().1;
    p.shelf.place = "mine".into();
    b.mac.set(victim, &p);
    a.change(A, "by a");
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.mac.secret(victim).as_deref(), Some("one"));
    assert_eq!(b.mac.secret(B), before);
    assert!(b.sharing.links().any(|(g, _)| g == group));
}

/// More than one message has room for, and someone who comes after it.
#[test]
fn a_large_one_gets_there_too() {
    let (mut servers, mut a, mut b, .., place) = team(Role::Write);
    for i in 0..120u8 {
        let mut p = login(&format!("{i}"));
        p.shelf.place = TEAM.into();
        p.notes = "x".repeat(20_000);
        a.mac.set(ItemId([100 + i; 16]), &p);
    }
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.says(&place).len(), 122);
    let mut c = Desk::first();
    let (with_c, _) = meet(&mut a, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    a.share_vault(with_c, Role::Write);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!(c.says(&place), a.says(TEAM));
}
