//! Devices that sync through a server that is honest, slow, forgetful or hostile. The names in brackets are
//! those of the design: E1 to E3 and F1 to F3 are the conditions for sync and for sharing.

use std::collections::BTreeSet;
use vault_crypto::{Entropy, OsEntropy};
use vault_sync::*;
use vault_types::{Digest, ItemId};

const RNG: &dyn Entropy = &OsEntropy;
const A: ItemId = ItemId([1; 16]);
const B: ItemId = ItemId([2; 16]);

/// An honest server: a list to which something is added only by whoever has seen all of it.
#[derive(Default, Clone)]
struct Server(Vec<Vec<u8>>);

impl Server {
    fn push(&mut self, at: usize, messages: Vec<Vec<u8>>) -> bool {
        let fits = at == self.0.len();
        if fits {
            self.0.extend(messages);
        }
        fits
    }
}

struct Phone {
    replica: Replica,
    at: usize,
}

impl Phone {
    fn first(server: &mut Server) -> Self {
        let (replica, messages) = Replica::found(RNG, Device::generate(RNG).unwrap()).unwrap();
        assert!(server.push(0, messages));
        let mut p = Self { replica, at: 0 };
        p.pull(server);
        p
    }

    fn pull(&mut self, server: &Server) {
        for m in &server.0[self.at..] {
            self.replica.receive(m).unwrap();
        }
        self.at = server.0.len();
    }

    fn write(&self, item: ItemId, content: Option<&str>) -> Vec<u8> {
        let replaces = self.versions(item).iter().map(|v| v.id).collect();
        self.replica.commit(RNG, &[Edit { item, replaces, content: content.map(str::as_bytes) }]).unwrap()
    }

    fn put(&mut self, server: &mut Server, item: ItemId, content: &str) {
        self.pull(server);
        let m = self.write(item, Some(content));
        assert!(server.push(self.at, vec![m]));
        self.pull(server);
    }

    fn versions(&self, item: ItemId) -> Vec<Version> {
        self.replica.items().unwrap().find(|(i, _)| **i == item).map_or(vec![], |(_, v)| v.to_vec())
    }

    fn reads(&self, item: ItemId) -> Vec<String> {
        let mut all: Vec<_> =
            self.versions(item).iter().map(|v| v.content.as_ref().map_or("(deleted)".into(), |c| String::from_utf8(c.to_vec()).unwrap())).collect();
        all.sort();
        all
    }

    fn list(&self) -> Vec<(PublicKeys, Role)> {
        self.replica.members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect()
    }

    fn id(&self) -> Digest {
        self.replica.device().public().id()
    }

    fn change(&mut self, server: &mut Server, list: Vec<(PublicKeys, Role)>, history: History) {
        self.pull(server);
        let messages = self.replica.change(RNG, list, history).unwrap();
        assert!(server.push(self.at, messages));
        self.pull(server);
    }

    fn remove(&mut self, server: &mut Server, other: &Phone) {
        let list = self.list().into_iter().filter(|(k, _)| k.id() != other.id()).collect();
        self.change(server, list, History::All);
    }

    /// The whole way: code, two letters, digits, and the new list.
    fn add(&mut self, server: &mut Server, role: Role, history: History) -> Phone {
        self.pull(server);
        let invitation = self.replica.invite(RNG).unwrap();
        let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
        let (applicant, reply) = invitation.answer(RNG, &request).unwrap();
        let (replica, digits) = joining.finish(&reply).unwrap();
        assert_eq!(digits, applicant.digits);
        assert_eq!(digits.len(), 6);
        let mut list = self.list();
        list.push((applicant.keys, role));
        self.change(server, list, history);
        let mut p = Phone { replica, at: 0 };
        assert!(!p.replica.joined() && p.replica.items().is_err());
        p.pull(server);
        assert_eq!(p.replica.role(), Ok(Some(role)));
        p
    }
}

fn pair() -> (Server, Phone, Phone) {
    let mut s = Server::default();
    let mut mac = Phone::first(&mut s);
    mac.put(&mut s, A, "one");
    let phone = mac.add(&mut s, Role::Write, History::All);
    (s, mac, phone)
}

#[test]
fn changes_go_both_ways_and_old_ones_reach_a_new_device() {
    let (mut s, mut mac, mut phone) = pair();
    assert_eq!(phone.reads(A), ["one"]);
    phone.put(&mut s, A, "two");
    mac.pull(&s);
    assert_eq!(mac.reads(A), ["two"]);
    mac.put(&mut s, B, "new");
    phone.pull(&s);
    assert_eq!(phone.reads(B), ["new"]);
    // The history from before the third device spans two lists with a key each.
    let third = mac.add(&mut s, Role::Read, History::All);
    assert_eq!((third.reads(A), third.reads(B)), (vec!["two".into()], vec!["new".into()]));
}

/// [E1]
#[test]
fn two_changes_at_once_both_stay_until_somebody_chooses() {
    let (mut s, mut mac, mut phone) = pair();
    let (m, p) = (mac.write(A, Some("mac")), phone.write(A, Some("phone")));
    // An honest server takes one of them, and the other has to look first.
    assert!(s.push(mac.at, vec![m]) && !s.push(phone.at, vec![p.clone()]));
    // Without that, both still arrive in the end, in either order.
    for m in [&s.0[s.0.len() - 1].clone(), &p] {
        mac.replica.receive(m).unwrap();
    }
    for m in [&p, &s.0[s.0.len() - 1]] {
        phone.replica.receive(m).unwrap();
    }
    s.push(s.0.len(), vec![p]);
    (mac.at, phone.at) = (s.0.len(), s.0.len());
    assert_eq!(mac.reads(A), ["mac", "phone"]);
    assert_eq!(phone.reads(A), ["mac", "phone"]);

    phone.put(&mut s, A, "phone");
    mac.pull(&s);
    assert_eq!((mac.reads(A), phone.reads(A)), (vec!["phone".to_string()], vec!["phone".to_string()]));
}

#[test]
fn deleting_what_another_device_changes_does_not_lose_the_change() {
    let (_, mut mac, mut phone) = pair();
    let (gone, kept) = (mac.write(A, None), phone.write(A, Some("kept")));
    for p in [&mut mac, &mut phone] {
        p.replica.receive(&gone).unwrap();
        p.replica.receive(&kept).unwrap();
        assert_eq!(p.reads(A), ["(deleted)", "kept"]);
    }
}

/// [E2]
#[test]
fn a_changed_message_is_never_accepted() {
    let (mut s, mut mac, phone) = pair();
    let at = s.0.len();
    mac.put(&mut s, A, "two");
    let list = mac.list();
    mac.change(&mut s, list, History::All);
    for m in &s.0[at..] {
        // The packages for others are passed over, whatever is in them.
        for i in (0..m.len()).step_by(37).chain(0..40).chain(m.len() - 80..m.len()) {
            let mut bad = m.clone();
            bad[i] ^= 1 << (i % 8);
            let mut p = Phone { replica: Replica::resume(copy(&phone), &phone.replica.checkpoint().unwrap()), at: 0 };
            p.pull(&Server(s.0[..at].to_vec()));
            assert_ne!(p.replica.receive(&bad), Ok(Received::New), "byte {i}");
            assert_eq!(p.reads(A), ["one"]);
        }
    }
}

fn copy(p: &Phone) -> Device {
    Device::from_bytes(&p.replica.device().expose()).unwrap()
}

/// [E2]
#[test]
fn a_message_that_was_left_out_is_missed() {
    let (mut s, mut mac, mut phone) = pair();
    let at = s.0.len();
    mac.put(&mut s, A, "two");
    mac.put(&mut s, B, "three");
    assert_eq!(phone.replica.receive(&s.0[at + 1]), Err(SyncError::Missing));
    assert_eq!(phone.reads(A), ["one"]);
    assert!(!phone.replica.conflicting());
    phone.pull(&s);
    assert_eq!(phone.reads(B), ["three"]);

    // Also when it is from one device, and only the word of another shows that it exists.
    let mut third = mac.add(&mut s, Role::Write, History::All);
    phone.pull(&s);
    let at = s.0.len();
    mac.put(&mut s, A, "hidden");
    third.put(&mut s, B, "seen");
    assert_eq!(phone.replica.receive(&s.0[at + 1]), Err(SyncError::Missing));
    phone.pull(&s);
    assert_eq!(phone.reads(A), ["hidden"]);
}

/// [E2] An old state is nothing new, and a shorter history is noticed.
#[test]
fn going_back_is_noticed() {
    let (mut s, mut mac, mut phone) = pair();
    let old = s.clone();
    mac.put(&mut s, A, "two");
    phone.pull(&s);
    for m in &old.0 {
        assert_eq!(phone.replica.receive(m), Ok(Received::Nothing));
    }
    assert_eq!(phone.reads(A), ["two"]);

    let note = Checkpoint::decode(&phone.replica.checkpoint().unwrap().encode()).unwrap();
    let mut again = Phone { replica: Replica::resume(copy(&phone), &note), at: 0 };
    again.pull(&old);
    assert_eq!(again.replica.reaches(&note), Err(SyncError::Missing));
    again.pull(&s);
    assert_eq!(again.replica.reaches(&note), Ok(()));
    assert_eq!(again.reads(A), ["two"]);
}

/// The server shows the two halves of a group different things, and later lets them meet.
#[test]
fn a_device_that_exists_twice_is_noticed() {
    let (_, mac, mut phone) = pair();
    let (x, y) = (mac.write(A, Some("x")), mac.write(A, Some("y")));
    phone.replica.receive(&x).unwrap();
    assert_eq!(phone.replica.receive(&y), Err(SyncError::Conflicting));
    assert_eq!(phone.reads(A), ["x"]);
    assert!(phone.replica.conflicting());
}

#[test]
fn while_something_conflicts_the_devices_stay_as_they_are() {
    let (_, mut mac, phone) = pair();
    let (x, y) = (phone.write(A, Some("x")), phone.write(A, Some("y")));
    mac.replica.receive(&x).unwrap();
    assert_eq!(mac.replica.receive(&y), Err(SyncError::Conflicting));
    assert_eq!(mac.replica.change(RNG, mac.list(), History::All).err(), Some(SyncError::Conflicting));
    assert!(mac.replica.invite(RNG).is_err());
    mac.replica.settle();
    assert!(mac.replica.change(RNG, mac.list(), History::All).is_ok());
}

/// Not even when another device that may do so makes the new list.
#[test]
fn a_list_from_elsewhere_also_waits_until_the_owner_has_looked() {
    let (mut s, mut mac, phone) = pair();
    let mut third = mac.add(&mut s, Role::Read, History::All);
    let (x, y) = (phone.write(A, Some("x")), phone.write(A, Some("y")));
    third.replica.receive(&x).unwrap();
    assert_eq!(third.replica.receive(&y), Err(SyncError::Conflicting));
    let list = mac.list().into_iter().filter(|(_, role)| *role != Role::Write).collect();
    // The author has seen what the third device has, and so counts it.
    mac.replica.receive(&x).unwrap();
    let new = mac.replica.change(RNG, list, History::All).unwrap();
    assert_eq!(third.replica.receive(&new[0]), Err(SyncError::Conflicting));
    assert_eq!(third.list().len(), 3);
    // What is known already can still be read again.
    s.0.iter().for_each(|m| assert_eq!(third.replica.receive(m), Ok(Received::Nothing)));
    third.replica.settle();
    assert_eq!(third.replica.receive(&new[0]), Ok(Received::New));
    assert_eq!(third.list().len(), 2);
}

/// What it wrote before it was stopped, and what nobody counted then, does not come back with the right.
#[test]
fn writing_again_after_a_pause_does_not_bring_back_what_was_left_out() {
    let (mut s, mut mac, mut phone) = pair();
    let late = phone.write(A, Some("late"));
    for role in [Role::Read, Role::Write] {
        let list = mac.list().into_iter().map(|(k, r)| if k.id() == phone.id() { (k, role) } else { (k, r) }).collect();
        mac.change(&mut s, list, History::All);
    }
    assert_eq!(mac.replica.receive(&late), Err(SyncError::Refused));
    assert_eq!(mac.reads(A), ["one"]);
    phone.pull(&s);
    phone.put(&mut s, A, "now");
    mac.pull(&s);
    assert_eq!(mac.reads(A), ["now"]);
}

/// [E3], [F2]
#[test]
fn a_removed_device_reads_and_writes_nothing_more() {
    let (mut s, mut mac, mut phone) = pair();
    let mut third = mac.add(&mut s, Role::Write, History::All);
    phone.pull(&s);
    let late = phone.write(A, Some("late"));
    mac.remove(&mut s, &phone);
    let at = s.0.len();
    mac.put(&mut s, A, "after");
    third.pull(&s);

    for p in [&mut mac, &mut third] {
        assert_eq!(p.replica.receive(&late), Err(SyncError::Refused));
        assert_eq!(p.reads(A), ["after"]);
        assert!(!p.replica.conflicting());
    }
    // It even gets everything from the server, and still cannot open what came after.
    for m in &s.0[phone.at..at] {
        phone.replica.receive(m).unwrap();
    }
    phone.replica.receive(&s.0[at]).unwrap();
    assert_eq!(phone.reads(A), ["one"]);
    assert_eq!(phone.replica.role(), Ok(None));
    assert_eq!(phone.replica.commit(RNG, &[Edit { item: B, replaces: vec![], content: Some(b"x") }]).err(), Some(SyncError::NotAllowed));
    // Nor can it come back under the same keys.
    let mut list = mac.list();
    list.push((phone.replica.device().public().clone(), Role::Write));
    assert_eq!(mac.replica.change(RNG, list, History::All).err(), Some(SyncError::NotAllowed));
}

/// What the removed device wrote before counts for all or for none: here one device had accepted more.
#[test]
fn a_removal_cannot_be_shown_to_some_with_more_history() {
    let (mut s, mut mac, phone) = pair();
    let mut third = mac.add(&mut s, Role::Write, History::All);
    let mut phone = Phone { at: phone.at, ..phone };
    phone.pull(&s);
    let hidden = phone.write(A, Some("hidden from the mac"));
    third.replica.receive(&hidden).unwrap();
    let at = s.0.len();
    mac.remove(&mut s, &phone);
    assert_eq!(third.replica.receive(&s.0[at]), Err(SyncError::Conflicting));
}

/// [F3]
#[test]
fn a_reader_cannot_write_and_a_writer_cannot_manage() {
    let mut s = Server::default();
    let mut mac = Phone::first(&mut s);
    mac.put(&mut s, A, "one");
    let reader = mac.add(&mut s, Role::Read, History::All);
    let mut writer = mac.add(&mut s, Role::Write, History::All);
    assert_eq!(reader.replica.commit(RNG, &[Edit { item: A, replaces: vec![], content: None }]).err(), Some(SyncError::NotAllowed));
    for p in [&reader, &writer] {
        assert_eq!(p.replica.change(RNG, mac.list(), History::All).err(), Some(SyncError::NotAllowed));
        assert!(p.replica.invite(RNG).is_err());
    }
    // Someone who was made a reader cannot use what they signed as a writer.
    let late = writer.write(A, Some("late"));
    let list = mac.list().into_iter().map(|(k, r)| if k.id() == writer.id() { (k, Role::Read) } else { (k, r) }).collect();
    mac.change(&mut s, list, History::All);
    writer.pull(&s);
    assert_eq!(mac.replica.receive(&late), Err(SyncError::Refused));
    // Whoever manages cannot leave the group without anyone in charge.
    let without = mac.list().into_iter().filter(|(k, _)| k.id() != mac.id()).collect();
    assert_eq!(mac.replica.change(RNG, without, History::All).err(), Some(SyncError::NotAllowed));
}

/// [F1] A newcomer gets the present and not the past, in bytes and not by politeness.
#[test]
fn a_newcomer_without_history_opens_only_what_is_written_again() {
    let mut s = Server::default();
    let mut mac = Phone::first(&mut s);
    mac.put(&mut s, A, "secret of the past");
    mac.put(&mut s, A, "now");
    let mut guest = mac.add(&mut s, Role::Write, History::FromNow);
    assert!(guest.reads(A).is_empty());
    let again = mac.replica.reissue(RNG, &[A]).unwrap();
    assert!(s.push(mac.at, vec![again]));
    guest.pull(&s);
    mac.pull(&s);
    assert_eq!((guest.reads(A), mac.reads(A)), (vec!["now".to_string()], vec!["now".to_string()]));
    guest.put(&mut s, A, "from the guest");
    mac.pull(&s);
    assert_eq!(mac.reads(A), ["from the guest"]);
}

#[test]
fn writing_again_keeps_a_conflict() {
    let (_, mut mac, mut phone) = pair();
    let (m, p) = (mac.write(A, Some("mac")), phone.write(A, Some("phone")));
    mac.replica.receive(&m).unwrap();
    mac.replica.receive(&p).unwrap();
    let again = mac.replica.reissue(RNG, &[A]).unwrap();
    for x in [&m, &p, &again] {
        phone.replica.receive(x).unwrap();
    }
    assert_eq!(phone.reads(A), ["mac", "phone"]);
}

/// A key of an epoch that is held back stops the reader instead of leaving a gap that looks like nothing.
#[test]
fn held_back_keys_are_missed() {
    let (mut s, mut mac, mut phone) = pair();
    let list = mac.list();
    let at = s.0.len();
    mac.change(&mut s, list, History::All);
    let packages = at + 1..s.0.len();
    mac.put(&mut s, A, "two");
    phone.replica.receive(&s.0[at]).unwrap();
    assert_eq!(phone.replica.receive(s.0.last().unwrap()), Err(SyncError::Missing));
    assert_eq!(phone.replica.commit(RNG, &[Edit { item: B, replaces: vec![], content: None }]).err(), Some(SyncError::Missing));
    for m in &s.0[packages] {
        phone.replica.receive(m).unwrap();
    }
    phone.replica.receive(s.0.last().unwrap()).unwrap();
    assert_eq!(phone.reads(A), ["two"]);
}

/// The server makes up a group of its own, with a real looking list, for a device that is joining.
#[test]
fn a_joining_device_takes_no_other_group() {
    let mut s = Server::default();
    let mac = Phone::first(&mut s);
    let invitation = mac.replica.invite(RNG).unwrap();
    let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
    let (_, reply) = invitation.answer(RNG, &request).unwrap();
    let (mut replica, _) = joining.finish(&reply).unwrap();
    let mut other = Server::default();
    let _ = Phone::first(&mut other);
    assert_eq!(replica.receive(&other.0[0]), Err(SyncError::Refused));
    assert!(!replica.joined() && replica.role().is_err() && replica.commit(RNG, &[]).is_err());
}

/// Somebody took a picture of the code, so they can open and replace both letters.
#[test]
fn someone_with_a_picture_of_the_code_shows_other_digits() {
    let mut s = Server::default();
    let mac = Phone::first(&mut s);
    let mut same = 0;
    for _ in 0..20 {
        let invitation = mac.replica.invite(RNG).unwrap();
        let code = invitation.code();
        let (victim, _request) = Joining::begin(RNG, &code).unwrap();
        let (_, forged) = Joining::begin(RNG, &code).unwrap();
        let (applicant, reply) = invitation.answer(RNG, &forged).unwrap();
        // They can pass the reply on, but not make another: the code names the number in it.
        let (_, digits) = victim.finish(&reply).unwrap();
        same += usize::from(digits == applicant.digits);
    }
    assert!(same <= 1);

    let (one, two) = (mac.replica.invite(RNG).unwrap(), mac.replica.invite(RNG).unwrap());
    let (victim, _) = Joining::begin(RNG, &one.code()).unwrap();
    let (_, request) = Joining::begin(RNG, &two.code()).unwrap();
    assert!(one.answer(RNG, &request).is_err());
    let (_, reply) = two.answer(RNG, &request).unwrap();
    assert!(victim.finish(&reply).is_err());
}

/// No other number is tried, and it is not called damage.
#[test]
fn unknown_numbers_are_refused_as_such() {
    let (s, mac, mut phone) = pair();
    let m = mac.write(A, Some("x"));
    // A map of five, then: 0 format, 1 suite, 2 kind.
    assert_eq!(m[..7], [0xa5, 0, 0, 1, 1, 2, 2]);
    for (at, value) in [(2, 1), (4, 0), (4, 2), (6, 4), (6, 0)] {
        let mut other = m.clone();
        other[at] = value;
        assert_eq!(phone.replica.receive(&other), Err(SyncError::Unsupported));
    }
    // One kind passed off as another is not even read.
    for (m, kind) in [(&m, 1), (&s.0[0], 2)] {
        let mut other = m.clone();
        other[6] = kind;
        assert_eq!(phone.replica.receive(&other), Err(SyncError::Refused));
    }
    let mut code = mac.replica.invite(RNG).unwrap().code();
    code[0] = 1;
    assert_eq!(Joining::begin(RNG, &code).err(), Some(SyncError::Unsupported));
}

#[test]
fn the_largest_item_fits_and_its_length_is_blurred() {
    let (_, mac, mut phone) = pair();
    let large = "x".repeat(vault_types::limits::ITEM_PLAIN);
    phone.replica.receive(&mac.write(A, Some(&large))).unwrap();
    assert_eq!(phone.reads(A), [large]);
    let sizes: BTreeSet<_> = ["", "a", &"a".repeat(800)].map(|c| mac.write(A, Some(c)).len()).into();
    // A commit after the first names one before it, but these are all the same one.
    assert_eq!(sizes.len(), 1);
    let too_much = "x".repeat(limits::CHANGES);
    let edit = Edit { item: A, replaces: vec![], content: Some(too_much.as_bytes()) };
    assert!(matches!(mac.replica.commit(RNG, &[edit]), Err(SyncError::Vault(_))));
}

/// Three devices edit, delete and settle at random, and get each other's messages late and in any order that
/// is possible. In the end all of them hold the same, and no version has gone that nobody replaced.
#[test]
fn in_any_order_everybody_ends_with_the_same() {
    for round in 0..12 {
        let mut s = Server::default();
        let mut mac = Phone::first(&mut s);
        let one = mac.add(&mut s, Role::Write, History::All);
        let two = mac.add(&mut s, Role::Write, History::All);
        let mut all = [mac, one, two];
        all.iter_mut().for_each(|p| p.pull(&s));
        let mut sent: Vec<Vec<u8>> = vec![];
        let mut dice = {
            let mut state = 0x9e37_79b9_7f4a_7c15u64.wrapping_mul(round + 1);
            move |n: usize| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                (state % n as u64) as usize
            }
        };
        for i in 0..40 {
            let p = &mut all[dice(3)];
            if dice(3) == 0 {
                let text = format!("{i}");
                let m = p.write([A, B][dice(2)], (dice(5) > 0).then_some(&text));
                p.replica.receive(&m).unwrap();
                sent.push(m);
            } else if !sent.is_empty() {
                // Too early is no harm, and says so.
                assert!(matches!(p.replica.receive(&sent[dice(sent.len())]), Ok(_) | Err(SyncError::Missing)));
            }
        }
        for p in &mut all {
            for _ in 0..sent.len() {
                for m in &sent {
                    assert!(matches!(p.replica.receive(m), Ok(_) | Err(SyncError::Missing)));
                }
            }
            for m in &sent {
                assert_eq!(p.replica.receive(m), Ok(Received::Nothing));
            }
        }
        let held = |p: &Phone| [A, B].map(|i| (p.versions(i).iter().map(|v| v.id).collect::<Vec<_>>(), p.reads(i)));
        assert_eq!(held(&all[0]), held(&all[1]));
        assert_eq!(held(&all[0]), held(&all[2]));
        // One that joins later, and one that starts again, come to the same.
        let checkpoint = all[0].replica.checkpoint().unwrap();
        let mut again = Phone { replica: Replica::resume(copy(&all[0]), &checkpoint), at: 0 };
        again.pull(&s);
        sent.iter().for_each(|m| assert!(again.replica.receive(m).is_ok()));
        assert_eq!(again.replica.reaches(&checkpoint), Ok(()));
        assert_eq!(held(&all[0]), held(&again));
    }
}
