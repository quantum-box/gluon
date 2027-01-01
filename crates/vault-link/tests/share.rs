//! Two people with real vaults and files. The server behaves like `sync/worker.js`. Every secret is a dummy.

mod common;

use common::*;
use std::collections::HashMap;
use vault_format::{Earlier, ItemKind, ItemPayload, Shelf};
use vault_link::*;
use vault_sync::*;
use vault_types::*;

#[derive(Default)]
struct Servers(HashMap<String, Server>);

impl Servers {
    fn call(&mut self, r: &Request) -> (u16, Vec<u8>) {
        if !self.0.contains_key(&r.group) && r.send.as_ref().is_none_or(|p| p.access.is_none()) {
            return (404, vec![]);
        }
        self.0.entry(r.group.clone()).or_default().call(r)
    }
}

/// One device, with everything that it keeps for sharing.
struct Desk {
    mac: Mac,
    sharing: Sharing,
}

impl Desk {
    fn with(mac: Mac) -> Self {
        let sharing = Sharing::new(&mac.home.path().join("share"));
        Self { mac, sharing }
    }
    fn first() -> Self {
        Self::with(Mac::first())
    }

    /// One round for every group, read again from the disk.
    fn round(&mut self, servers: &mut Servers) -> Tended {
        let own = self.mac.link.as_mut().unwrap();
        exchange(own, &mut self.mac.vault, &self.mac.s, servers);
        if own.replica().joined() {
            own.step(&mut self.mac.vault, &self.mac.s, RNG).unwrap();
            exchange(own, &mut self.mac.vault, &self.mac.s, servers);
        }
        for (_, link) in self.sharing.links() {
            exchange(link, &mut self.mac.vault, &self.mac.s, servers);
        }
        self.sharing.tend(own, &mut self.mac.vault, &self.mac.s, RNG).unwrap()
    }
    fn restart(&mut self) {
        self.mac.restart();
        self.sharing = Sharing::new(&self.mac.home.path().join("share"));
    }
    fn share(&mut self, item: ItemId, with: Digest, role: Role) -> Digest {
        self.sharing.share(self.mac.link.as_ref().unwrap(), &self.mac.vault, &self.mac.s, RNG, item, with, role, false).unwrap()
    }
    fn own(&self) -> &Link {
        self.mac.link.as_ref().unwrap()
    }
    fn received(&self) -> Vec<Incoming> {
        self.sharing.received(self.own()).unwrap()
    }
    fn got(&self) -> Option<String> {
        self.mac.secret(self.received().first()?.item)
    }
    fn add(&mut self, servers: &mut Servers) -> Self {
        let group = hex(&self.own().replica().group());
        let new = self.mac.add(servers.0.entry(group).or_default());
        Self::with(new)
    }
    fn remove(&mut self, id: Digest) {
        let link = self.mac.link.as_mut().unwrap();
        let list = link.replica().members().unwrap().filter(|(i, _)| **i != id).map(|(_, m)| (m.keys.clone(), m.role)).collect();
        link.change(&mut self.mac.vault, &self.mac.s, RNG, list, History::All).unwrap();
    }
}

fn hex(d: &Digest) -> String {
    d.0.iter().map(|b| format!("{b:02x}")).collect()
}

fn exchange(link: &mut Link, vault: &mut Vault, s: &vault_protocol::Session, servers: &mut Servers) {
    loop {
        let r = link.request().unwrap();
        let (status, body) = servers.call(&r);
        match link.answered(vault, s, &r, status, &body) {
            Ok(Outcome::More) => {}
            // Only who has just come, and only until the owner has written a note that they can read.
            Err(SyncError::Missing) if !link.replica().joined() => return,
            done => {
                done.unwrap();
                return;
            }
        }
    }
}

/// Until nobody has anything left to do.
fn settle(servers: &mut Servers, desks: &mut [&mut Desk]) {
    for round in 0..40 {
        let before: usize = servers.0.values().map(|s| s.messages.len()).sum();
        let mut busy = false;
        for d in desks.iter_mut() {
            let told = d.round(servers);
            busy |= !told.sending.is_empty() || told.brought > 0;
            // Everything that counts is on the disk, unless a note still waits.
            if round % 3 == 2 && told.sending.is_empty() {
                d.restart();
            }
        }
        let quiet = !busy && before == servers.0.values().map(|s| s.messages.len()).sum::<usize>();
        if quiet && round > 3 && round % 3 != 2 {
            return;
        }
    }
    panic!("it never ends");
}

/// Returns how each calls the other.
fn meet(a: &mut Desk, b: &mut Desk) -> (Digest, Digest) {
    let greeting = a.sharing.greet(a.own(), &a.mac.vault, &a.mac.s, RNG).unwrap();
    let (answering, letter) = b.sharing.answer(b.own(), RNG, &greeting.code()).unwrap();
    let (for_a, reply) = greeting.answer(RNG, &letter).unwrap();
    let for_b = answering.finish(&reply).unwrap();
    assert_eq!(for_a.digits, for_b.digits);
    let at_a = a.sharing.keep(a.mac.link.as_ref().unwrap(), &a.mac.vault, &a.mac.s, for_a, "Dummy B").unwrap();
    let at_b = b.sharing.keep(b.mac.link.as_ref().unwrap(), &b.mac.vault, &b.mac.s, for_b, "Dummy A").unwrap();
    assert_eq!(at_a, at_b);
    (at_a, at_b)
}

/// A has two items and shares the first one with B.
fn sharing(role: Role) -> (Servers, Desk, Desk, Digest, Digest) {
    let mut servers = Servers::default();
    let (mut a, mut b) = (Desk::first(), Desk::first());
    a.mac.set(A, &login("shared"));
    a.mac.set(B, &login("private"));
    b.mac.set(B, &login("of b"));
    let (contact, _) = meet(&mut a, &mut b);
    settle(&mut servers, &mut [&mut a, &mut b]);
    let group = a.share(A, contact, role);
    settle(&mut servers, &mut [&mut a, &mut b]);
    (servers, a, b, contact, group)
}

#[test]
fn only_the_shared_item_reaches_the_other_person() {
    let (_, a, b, contact, group) = sharing(Role::Read);
    assert_eq!(b.got().as_deref(), Some("shared"));
    let got = &b.received()[0];
    assert_eq!((got.group, got.contact, got.role), (group, contact, Some(Role::Read)));
    assert_ne!(got.item, A);
    assert_eq!(b.mac.vault.items(&b.mac.s).unwrap().len(), 2);
    assert_eq!(b.mac.secret(B).as_deref(), Some("of b"));
    assert!(a.received().is_empty());
    assert_eq!(a.mac.vault.items(&a.mac.s).unwrap(), [A, B]);
    assert_eq!(a.sharing.contacts(a.own()).unwrap()[0].name, "Dummy B");
}

#[test]
fn a_writer_changes_it_for_both_and_a_reader_only_at_home() {
    let (mut servers, mut a, mut b, contact, _) = sharing(Role::Write);
    let item = b.received()[0].item;
    b.mac.set(item, &login("by b"));
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("by b"));

    a.share(A, contact, Role::Read);
    settle(&mut servers, &mut [&mut a, &mut b]);
    b.mac.set(item, &login("only here"));
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("by b"));
    assert_eq!(b.round(&mut servers).kept, [item]);
    a.mac.set(A, &login("newer"));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.got().as_deref(), Some("only here"));
    b.sharing.follow(&mut b.mac.vault, &b.mac.s, item).unwrap();
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(b.got().as_deref(), Some("newer"));
    assert!(b.round(&mut servers).kept.is_empty());
}

/// Neither side gets to see how the other one keeps it, and nobody sends anything because of it.
#[test]
fn how_it_is_kept_stays_with_each_owner() {
    let (mut servers, mut a, mut b, ..) = sharing(Role::Write);
    let item = b.received()[0].item;
    let shelf = |tag: &str, favorite| {
        let mut s = Shelf::default();
        (s.favorite, s.tags, s.place, s.changed) = (favorite, vec![tag.into()], tag.into(), 9);
        s.earlier = vec![Earlier { secret: format!("before {tag}"), until: 7 }];
        s.keep(vault_format::Part::Notes, "", tag, false, 8);
        s
    };
    let keep = |d: &mut Desk, item, s: Shelf| {
        let mut p = d.mac.vault.read(&d.mac.s, item).unwrap().1;
        p.shelf = s;
        d.mac.set(item, &p);
    };
    let kept = |d: &Desk, item| d.mac.vault.read(&d.mac.s, item).unwrap().1.shelf.clone();
    let sent = |servers: &Servers, group: &Digest| servers.0[&hex(group)].messages.len();
    let group = b.received()[0].group;
    let before = sent(&servers, &group);
    keep(&mut a, A, shelf("of a", true));
    keep(&mut b, item, shelf("of b", false));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(sent(&servers, &group), before, "nothing that concerns the other one has changed");
    assert!(kept(&a, A) == shelf("of a", true) && kept(&b, item) == shelf("of b", false));

    let mut p = b.mac.vault.read(&b.mac.s, item).unwrap().1;
    p.secret = "by b".into();
    b.mac.set(item, &p);
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("by b"));
    assert!(kept(&a, A) == shelf("of a", true) && kept(&b, item) == shelf("of b", false));
}

/// But all of it goes to the owner's other devices.
#[test]
fn how_it_is_kept_reaches_the_owners_other_devices() {
    let mut servers = Servers::default();
    let mut a = Desk::first();
    a.mac.set(A, &login("mine"));
    let mut other = a.add(&mut servers);
    let mut p = login("mine");
    (p.shelf.favorite, p.shelf.archived, p.shelf.tags, p.shelf.place) = (true, true, vec!["t".into()], "p".into());
    p.shelf.earlier = vec![Earlier { secret: "old".into(), until: 7 }];
    a.mac.set(A, &p);
    settle(&mut servers, &mut [&mut a, &mut other]);
    assert!(other.mac.vault.read(&other.mac.s, A).unwrap().1.shelf == p.shelf);
}

#[test]
fn both_versions_stay_until_someone_chooses() {
    let (mut servers, mut a, mut b, ..) = sharing(Role::Write);
    let item = b.received()[0].item;
    a.mac.set(A, &login("by a"));
    b.mac.set(item, &login("by b"));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(a.round(&mut servers).conflicts, [A]);
    assert_eq!((a.mac.secret(A).as_deref(), b.got().as_deref()), (Some("by a"), Some("by b")));
    let seen: Vec<_> = b.sharing.choices(item).unwrap().iter().map(|c| c.id).collect();
    assert_eq!(seen.len(), 2);
    b.sharing.choose(&mut b.mac.vault, &b.mac.s, RNG, item, &seen, None).unwrap();
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("by b"));
    assert!(a.round(&mut servers).conflicts.is_empty());
}

#[test]
fn what_was_taken_back_no_longer_changes() {
    let (mut servers, mut a, mut b, contact, group) = sharing(Role::Write);
    let item = b.received()[0].item;
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    a.mac.set(A, &login("after"));
    b.mac.set(item, &login("mine now"));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!((a.mac.secret(A).as_deref(), b.mac.secret(item).as_deref()), (Some("after"), Some("mine now")));
    assert!(b.received().is_empty() && a.sharing.shared(a.own()).unwrap().is_empty());
    // Again, in a new group, so with a new name there.
    let again = a.share(A, contact, Role::Read);
    assert_ne!(again, group);
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.got().as_deref(), Some("after"));
    assert_eq!(b.mac.secret(item).as_deref(), Some("mine now"));
}

#[test]
fn new_devices_on_both_sides_get_it_and_removed_ones_do_not() {
    let (mut servers, mut a, mut b, _, group) = sharing(Role::Write);
    let (mut a2, mut b2) = (a.add(&mut servers), b.add(&mut servers));
    settle(&mut servers, &mut [&mut a, &mut b, &mut a2, &mut b2]);
    let count = |d: &mut Desk| d.sharing.links().find(|(g, _)| *g == group).unwrap().1.replica().members().unwrap().count();
    assert_eq!((count(&mut a), count(&mut b2)), (4, 4));
    assert_eq!((a2.mac.secret(A).as_deref(), b2.got().as_deref()), (Some("shared"), Some("shared")));
    assert_eq!(a2.sharing.shared(a2.own()).unwrap().len(), 1);

    // Each of them can change it, and nothing is a conflict.
    let item = b2.received()[0].item;
    b2.mac.set(item, &login("by b2"));
    settle(&mut servers, &mut [&mut b2, &mut b, &mut a2, &mut a]);
    assert_eq!((a.mac.secret(A).as_deref(), b.got().as_deref()), (Some("by b2"), Some("by b2")));
    for d in [&mut a, &mut a2, &mut b, &mut b2] {
        assert!(d.round(&mut servers).conflicts.is_empty());
    }

    // B loses the second one. Whoever has it now sees nothing new, though A never heard of it from B's owner.
    let lost = b2.own().replica().me();
    b.remove(lost);
    settle(&mut servers, &mut [&mut b, &mut a, &mut a2]);
    assert_eq!(count(&mut a), 3);
    a.mac.set(A, &login("not for the lost one"));
    settle(&mut servers, &mut [&mut a, &mut a2, &mut b]);
    assert_eq!(b.got().as_deref(), Some("not for the lost one"));
    b2.round(&mut servers);
    assert_eq!(b2.mac.secret(item).as_deref(), Some("by b2"));
}

#[test]
fn deleting_ends_it_only_from_the_side_of_its_owner() {
    let (mut servers, mut a, mut b, ..) = sharing(Role::Write);
    let item = b.received()[0].item;
    let base = b.mac.vault.revision(&b.mac.s, item).unwrap();
    b.mac.vault.delete(&b.mac.s, RequestId([8; 16]), item, base).unwrap();
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("shared"));

    // Also with a program that insists.
    let seen: Vec<_> = b.sharing.choices(item).unwrap().iter().map(|c| c.id).collect();
    b.sharing.choose(&mut b.mac.vault, &b.mac.s, RNG, item, &seen, None).unwrap();
    settle(&mut servers, &mut [&mut b, &mut a]);
    assert!(a.sharing.choices(A).unwrap()[0].content.as_ref().unwrap().is_none());
    assert_eq!(a.mac.secret(A).as_deref(), Some("shared"));

    let (mut servers, mut a, mut b, ..) = sharing(Role::Write);
    let base = a.mac.vault.revision(&a.mac.s, A).unwrap();
    a.mac.vault.delete(&a.mac.s, RequestId([9; 16]), A, base).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.mac.vault.items(&b.mac.s).unwrap(), [B]);
    assert!(a.sharing.shared(a.own()).unwrap().is_empty() && b.received().is_empty());
}

/// For everybody else it is as if it were deleted, and it comes back to them as well.
#[test]
fn what_its_owner_puts_in_the_trash_is_gone_until_it_comes_back() {
    let (mut servers, mut a, mut b, ..) = sharing(Role::Write);
    let trash = |d: &mut Desk, item, at| {
        let mut p = d.mac.vault.read(&d.mac.s, item).unwrap().1;
        p.shelf.trashed = at;
        d.mac.set(item, &p);
    };
    trash(&mut a, A, Some(7));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.mac.vault.items(&b.mac.s).unwrap(), [B]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("shared"));
    trash(&mut a, A, None);
    settle(&mut servers, &mut [&mut a, &mut b]);
    let item = b.received()[0].item;
    assert_eq!(b.mac.secret(item).as_deref(), Some("shared"));
    // Who only got it hides it from themselves alone, and still has what comes later.
    trash(&mut b, item, Some(7));
    settle(&mut servers, &mut [&mut b, &mut a]);
    a.mac.set(A, &login("later"));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("later"));
    let p = b.mac.vault.read(&b.mac.s, item).unwrap().1;
    assert!(p.secret == "later" && p.shelf.trashed == Some(7));
}

/// A program that insists could fill another person's vault with what they never see.
#[test]
fn nobody_sends_what_its_receiver_would_not_see() {
    let (mut servers, mut a, mut b, ..) = sharing(Role::Read);
    a.mac.set(A, &ItemPayload::new(ItemKind::Made, "x"));
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert_eq!(b.mac.secret(b.received()[0].item).as_deref(), Some("shared"));
}

#[test]
fn someone_can_have_several_and_one_can_go_to_several() {
    let (mut servers, mut a, mut b, contact, group) = sharing(Role::Read);
    let mut c = Desk::first();
    let (other, _) = meet(&mut a, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!(a.share(A, other, Role::Write), group);
    a.share(B, contact, Role::Read);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!((b.received().len(), c.received().len()), (2, 1));
    let item = c.received()[0].item;
    c.mac.set(item, &login("by c"));
    settle(&mut servers, &mut [&mut c, &mut a, &mut b]);
    assert!(b.received().iter().any(|r| b.mac.secret(r.item).as_deref() == Some("by c")));
    // Taken back from one, it stays with the other.
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!((b.received().len(), c.received().len()), (1, 1));
    // Once more to the one who left: in a group of its own, and both go on.
    let again = a.share(A, contact, Role::Read);
    assert_ne!(again, group);
    assert_eq!(a.share(A, other, Role::Write), group);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    c.mac.set(item, &login("by c again"));
    settle(&mut servers, &mut [&mut c, &mut a, &mut b]);
    assert_eq!(a.mac.secret(A).as_deref(), Some("by c again"));
    assert!(b.received().iter().any(|r| b.mac.secret(r.item).as_deref() == Some("by c again")));
}

/// Otherwise a friend's code could be passed off as one for an own device, and the whole vault would go there.
#[test]
fn a_code_for_a_person_is_none_for_a_device() {
    let (a, b) = (Desk::first(), Desk::first());
    let person = a.sharing.greet(a.own(), &a.mac.vault, &a.mac.s, RNG).unwrap().code();
    let device = a.own().replica().invite(RNG).unwrap().code();
    assert_eq!(Joining::begin(RNG, &person).err(), Some(SyncError::Refused));
    assert_eq!(b.sharing.answer(b.own(), RNG, &device).err(), Some(SyncError::Refused));
    // Also if someone has changed what the code says it is.
    let mut changed = person.to_vec();
    changed[0] = device[0];
    let greeting = a.sharing.greet(a.own(), &a.mac.vault, &a.mac.s, RNG).unwrap();
    changed[1..].copy_from_slice(&greeting.code()[1..]);
    let (joining, letter) = Joining::begin(RNG, &changed).unwrap();
    let (_, reply) = greeting.answer(RNG, &letter).unwrap();
    assert_eq!(joining.finish(&reply).err(), Some(SyncError::Refused));
}

/// Someone who can write to the disk puts the folder of a shared item where the one for the own devices is.
#[test]
fn a_folder_of_one_group_does_not_open_as_another() {
    let (_, a, _, _, group) = sharing(Role::Write);
    let (own, item) = (a.mac.folder(), a.mac.home.path().join("share").join(hex(&group)));
    for file in ["record", "messages"] {
        std::fs::copy(item.join(file), own.join(file)).unwrap();
    }
    assert!(Link::open(&own, &a.mac.vault, &a.mac.s).is_err());
}

#[test]
fn what_came_from_someone_is_not_passed_on() {
    let (_, _, mut b, contact, _) = sharing(Role::Write);
    let item = b.received()[0].item;
    let own = b.mac.link.as_ref().unwrap();
    assert_eq!(b.sharing.share(own, &b.mac.vault, &b.mac.s, RNG, item, contact, Role::Read, false), Err(SyncError::NotAllowed));
}

#[test]
fn someone_is_forgotten_only_when_nothing_is_shared_with_them() {
    let (mut servers, mut a, mut b, contact, group) = sharing(Role::Read);
    assert_eq!(a.sharing.forget(a.mac.link.as_ref().unwrap(), contact), Err(SyncError::NotAllowed));
    let item = b.received()[0].item;
    b.sharing.forget(b.mac.link.as_ref().unwrap(), contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert!(b.sharing.contacts(b.own()).unwrap().is_empty() && b.received().is_empty());
    assert_eq!(b.mac.secret(item).as_deref(), Some("shared"));
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    a.sharing.forget(a.mac.link.as_ref().unwrap(), contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b]);
    assert!(a.sharing.contacts(a.own()).unwrap().is_empty());
    assert_eq!(std::fs::read_dir(a.mac.home.path().join("share")).unwrap().count(), 0);
}

#[test]
fn no_device_ever_takes_an_item_of_someone_else_for_its_own() {
    let mut servers = Servers::default();
    let (mut a, mut b) = (Desk::first(), Desk::first());
    a.mac.set(A, &login("shared"));
    let (contact, _) = meet(&mut a, &mut b);
    settle(&mut servers, &mut [&mut a, &mut b]);
    let mut b2 = b.add(&mut servers);
    let foreign = |d: &Desk| d.sharing.foreign(d.own()).unwrap();
    let foreign_now = |d: &Desk| d.mac.vault.items(&d.mac.s).unwrap().iter().all(|i| *i == B || foreign(d).contains(i));
    a.share(A, contact, Role::Read);
    // The server of the own devices does not answer for a while. What the other person gives goes on.
    b.mac.set(B, &login("of b"));
    b.mac.link.as_mut().unwrap().step(&mut b.mac.vault, &b.mac.s, RNG).unwrap();
    for _ in 0..12 {
        a.round(&mut servers);
        for (_, link) in b.sharing.links() {
            exchange(link, &mut b.mac.vault, &b.mac.s, &mut servers);
        }
        b.sharing.tend(b.mac.link.as_mut().unwrap(), &mut b.mac.vault, &b.mac.s, RNG).unwrap();
    }
    assert_eq!(b.received().len(), 1);
    // The second one hears only from the first, never from the other person.
    let mut came = false;
    for _ in 0..30 {
        a.round(&mut servers);
        b.round(&mut servers);
        let own = b2.mac.link.as_mut().unwrap();
        exchange(own, &mut b2.mac.vault, &b2.mac.s, &mut servers);
        if own.replica().joined() {
            own.step(&mut b2.mac.vault, &b2.mac.s, RNG).unwrap();
        }
        came |= b2.mac.vault.items(&b2.mac.s).unwrap().len() == 2;
        assert!(foreign_now(&b) && foreign_now(&b2));
    }
    assert!(came && b2.received().is_empty());

    // It stays so after it was taken back, until that person is forgotten.
    settle(&mut servers, &mut [&mut a, &mut b, &mut b2]);
    let group = a.sharing.shared(a.own()).unwrap()[0].group;
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b, &mut b2]);
    assert!(b.received().is_empty() && foreign(&b).len() == 1 && foreign(&b2).len() == 1);
    b.sharing.forget(b.mac.link.as_ref().unwrap(), contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b, &mut b2]);
    assert!(foreign(&b).is_empty() && foreign(&b2).is_empty());
}

#[test]
fn programs_there_may_use_it_only_while_its_owner_allows_that() {
    let (mut servers, mut a, mut b, contact, group) = sharing(Role::Read);
    let mut b2 = b.add(&mut servers);
    let barred = |d: &Desk| d.sharing.barred(d.own()).unwrap().len();
    settle(&mut servers, &mut [&mut a, &mut b, &mut b2]);
    assert_eq!((barred(&b), barred(&b2)), (1, 1));
    for programs in [true, false, true] {
        let own = a.mac.link.as_ref().unwrap();
        assert_eq!(a.sharing.share(own, &a.mac.vault, &a.mac.s, RNG, A, contact, Role::Read, programs).unwrap(), group);
        settle(&mut servers, &mut [&mut a, &mut b, &mut b2]);
        let wanted = usize::from(!programs);
        assert_eq!((barred(&b), barred(&b2)), (wanted, wanted));
    }
    a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
    settle(&mut servers, &mut [&mut a, &mut b, &mut b2]);
    assert_eq!((barred(&b), barred(&b2)), (1, 1));
}

/// Two devices of the owner. The role and the programs are taken back at once, each on another device.
#[test]
fn of_two_changes_at_once_the_stricter_role_and_the_stricter_programs_hold() {
    for swapped in [false, true] {
        let (mut servers, mut a, mut b, contact, group) = sharing(Role::Write);
        let mut a2 = a.add(&mut servers);
        let link = a.mac.link.as_mut().unwrap();
        let list = link.replica().members().unwrap().map(|(_, m)| (m.keys.clone(), Role::Manage)).collect();
        link.change(&mut a.mac.vault, &a.mac.s, RNG, list, History::All).unwrap();
        settle(&mut servers, &mut [&mut a, &mut a2, &mut b]);
        let share = |d: &mut Desk, role, programs| {
            let own = d.mac.link.as_ref().unwrap();
            assert_eq!(d.sharing.share(own, &d.mac.vault, &d.mac.s, RNG, A, contact, role, programs).unwrap(), group);
        };
        let at_b = |b: &Desk| (b.received()[0].role, b.received()[0].programs, b.sharing.barred(b.own()).unwrap().len());
        share(&mut a, Role::Write, true);
        settle(&mut servers, &mut [&mut a, &mut a2, &mut b]);
        assert_eq!(at_b(&b), (Some(Role::Write), true, 0));
        let (one, other) = if swapped { (&mut a2, &mut a) } else { (&mut a, &mut a2) };
        share(one, Role::Read, true);
        share(other, Role::Write, false);
        settle(&mut servers, &mut [&mut a, &mut a2, &mut b]);
        assert_eq!(at_b(&b), (Some(Role::Read), false, 1));
        // Whoever has seen that can give it again.
        share(&mut a2, Role::Write, true);
        settle(&mut servers, &mut [&mut a, &mut a2, &mut b]);
        assert_eq!(at_b(&b), (Some(Role::Write), true, 0));
        // Taken back on one, and changed on the other.
        a.sharing.take_back(a.mac.link.as_ref().unwrap(), group, contact).unwrap();
        share(&mut a2, Role::Write, true);
        settle(&mut servers, &mut [&mut a, &mut a2, &mut b]);
        assert_eq!((b.received().first().and_then(|r| r.role), b.sharing.barred(b.own()).unwrap().len()), (None, 1));
    }
}

/// What is of no use any more goes here too, and who comes later still gets what counts.
#[test]
fn a_shared_item_that_changes_often_does_not_fill_the_server() {
    let (mut servers, mut a, mut b, _, group) = sharing(Role::Write);
    let item = b.received()[0].item;
    let large = |i: usize| {
        let mut p = login(&format!("number {i}"));
        p.notes = "x".repeat(30_000);
        p
    };
    for i in 0..30 {
        let (d, item) = if i % 2 == 0 { (&mut a, A) } else { (&mut b, item) };
        d.mac.set(item, &large(i));
        settle(&mut servers, &mut [&mut a, &mut b]);
    }
    let room = |servers: &Servers| servers.0[&hex(&group)].used();
    assert!(room(&servers) < 600_000, "{}", room(&servers));
    assert!(servers.0[&hex(&group)].base > 0);
    assert_eq!((a.mac.secret(A).as_deref(), b.got().as_deref()), (Some("number 29"), Some("number 29")));

    let mut c = Desk::first();
    let (with_c, _) = meet(&mut a, &mut c);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!(a.share(A, with_c, Role::Read), group);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c]);
    assert_eq!(c.got().as_deref(), Some("number 29"));
    // So do all own devices that come later.
    let mut other = b.add(&mut servers);
    settle(&mut servers, &mut [&mut a, &mut b, &mut c, &mut other]);
    assert_eq!(other.got().as_deref(), Some("number 29"));
}
