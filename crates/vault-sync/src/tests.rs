//! Members that do not keep to the rules: they hold real keys and sign whatever they like.

use crate::wire::*;
use crate::*;
use std::collections::BTreeMap;
use vault_crypto::{EpochKey, Key, OsEntropy};
use vault_types::ItemId;

const RNG: &dyn Entropy = &OsEntropy;
const ITEM: ItemId = ItemId([1; 16]);

struct Group {
    mac: Replica,
    phone: Replica,
    messages: Vec<Vec<u8>>,
    /// The key of the list that is current, as every member has it.
    key: Vec<u8>,
}

fn join(mac: &mut Replica, messages: &mut Vec<Vec<u8>>, role: Role, history: History) -> Replica {
    let invitation = mac.invite(RNG).unwrap();
    let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
    let (applicant, reply) = invitation.answer(RNG, &request).unwrap();
    let (mut new, _) = joining.finish(&reply).unwrap();
    let mut list: Vec<_> = mac.members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect();
    list.push((applicant.keys, role));
    let change = mac.change(RNG, list, history).unwrap();
    change.iter().for_each(|m| assert!(mac.receive(m).is_ok()));
    messages.extend(change);
    messages.iter().for_each(|m| assert!(new.receive(m).is_ok()));
    new
}

fn group() -> Group {
    let (mut mac, mut messages) = Replica::found(RNG, Device::generate(RNG).unwrap()).unwrap();
    let first = mac.commit(RNG, &[Edit { item: ITEM, replaces: vec![], content: Some(b"one") }]).unwrap();
    mac.receive(&first).unwrap();
    messages.push(first);
    let phone = join(&mut mac, &mut messages, Role::Write, History::All);
    let package = messages.iter().rev().find_map(|m| {
        let p = Package::decode(Envelope::read(m).unwrap().body).ok()?;
        p.open(&phone.device().open).ok()
    });
    let key = package.unwrap()[&2].expose().to_vec();
    Group { mac, phone, messages, key }
}

impl Group {
    fn key(&self) -> Key<EpochKey> {
        Key::from_bytes(&self.key).unwrap()
    }

    fn list(&self) -> (Digest, State) {
        let m = self.messages.iter().rev().find(|m| Envelope::read(m).unwrap().kind == Kind::State).unwrap();
        let e = Envelope::read(m).unwrap();
        (e.digest, State::decode(e.body).unwrap())
    }

    /// The next list, as the Mac would make it.
    fn next(&self) -> State {
        let (digest, s) = self.list();
        let seen = Checkpoint::decode(&self.mac.checkpoint().unwrap().encode()).unwrap();
        let seen = seen_of(&seen);
        State { number: 3, previous: Some(digest), check: epoch_check(&self.key(), &s.group, 3), seen, ..s }
    }

    fn header(&self) -> Header {
        let (state, s) = self.list();
        let device = self.phone.device().public().id();
        let seen = self.next().seen.into_iter().filter(|m| m.device != device).collect();
        Header { group: s.group, state, device, count: 1, previous: None, seen }
    }

    fn signed(&self, h: &Header, by: &Replica) -> Vec<u8> {
        let changes = encode_changes([(ITEM, &[][..], Some(&b"forged"[..]))].into_iter());
        let body = h.seal(RNG, &commit_key(&self.key(), &h.group, self.list().1.number), &changes).unwrap();
        envelope(Kind::Commit, &body, Some(&by.device().sign)).unwrap()
    }
}

fn seen_of(c: &Checkpoint) -> Vec<Mark> {
    let bytes = c.encode();
    let mut r = vault_format::cbor::Reader::new(&bytes, limits::MESSAGE).unwrap();
    r.map(4).unwrap();
    r.f(0).unwrap().u64().unwrap();
    r.f(1).unwrap().bytes(32).unwrap();
    r.f(2).unwrap().bytes(32).unwrap();
    read_marks(r.f(3).unwrap()).unwrap()
}

fn sign(s: &State, by: &Replica) -> Vec<u8> {
    envelope(Kind::State, &s.encode(), Some(&by.device().sign)).unwrap()
}

#[test]
fn the_forger_can_make_what_is_right() {
    // Otherwise the tests below would pass for the wrong reason.
    let mut g = group();
    let m = g.signed(&g.header(), &g.phone);
    assert_eq!(g.mac.receive(&m), Ok(Received::New));
    let mut g = group();
    assert_eq!(g.phone.receive(&sign(&g.next(), &g.mac)), Ok(Received::New));
}

/// [SY-01, SY-09] Being able to seal something to a device, or being in the list, gives no right to change it.
#[test]
fn only_who_manages_makes_a_list() {
    let mut g = group();
    let phone = g.phone.device().public().id();
    let mut takeover = g.next();
    takeover.author = phone;
    takeover.members.get_mut(&phone).unwrap().role = Role::Manage;
    let m = sign(&takeover, &g.phone);
    assert_eq!(g.mac.receive(&m), Err(SyncError::Refused));
    // In the name of the Mac, but not with its key.
    let m = sign(&g.next(), &g.phone);
    assert_eq!(g.mac.receive(&m), Err(SyncError::Refused));
    // By somebody who was never in it.
    let stranger = Device::generate(RNG).unwrap();
    let mut s = g.next();
    s.author = stranger.public().id();
    s.members.insert(s.author, Member { keys: stranger.public().clone(), role: Role::Manage, since: 1 });
    let m = envelope(Kind::State, &s.encode(), Some(&stranger.sign)).unwrap();
    assert_eq!(g.mac.receive(&m), Err(SyncError::Refused));
    assert!(!g.mac.conflicting());
}

#[test]
fn a_list_must_follow_the_last_one() {
    type Break = fn(&mut State);
    let wrong: [(Break, SyncError); 9] = [
        (|s| s.number = 4, SyncError::Missing),
        (|s| s.number = 2, SyncError::Refused),
        (|s| s.previous = Some(Digest([7; 32])), SyncError::Refused),
        (|s| s.previous = None, SyncError::Refused),
        (|s| s.group = Digest([7; 32]), SyncError::Refused),
        (|s| s.members.get_mut(&s.author).unwrap().role = Role::Write, SyncError::Refused),
        (|s| { s.members.remove(&s.author); }, SyncError::Refused),
        // A device that already is here is told that it may read less.
        (|s| s.members.values_mut().for_each(|m| m.since = 2), SyncError::Refused),
        // The Mac claims to have seen something that nobody here has.
        (|s| s.seen[0].count += 1, SyncError::Missing),
    ];
    for (i, (change, expected)) in wrong.into_iter().enumerate() {
        let mut g = group();
        let mut s = g.next();
        change(&mut s);
        let m = sign(&s, &g.mac);
        assert_eq!(g.phone.receive(&m), Err(expected), "case {i}");
    }
    let mut g = group();
    let mut s = g.next();
    s.seen[0].last = Digest([7; 32]);
    let m = sign(&s, &g.mac);
    assert_eq!(g.phone.receive(&m), Err(SyncError::Conflicting));
}

/// [SY-11] The one who manages tells two devices different things.
#[test]
fn two_lists_after_the_same_one_are_noticed() {
    let mut g = group();
    let mut other = g.next();
    other.members.remove(&g.phone.device().public().id());
    let (one, two) = (sign(&g.next(), &g.mac), sign(&other, &g.mac));
    g.phone.receive(&one).unwrap();
    assert_eq!(g.phone.receive(&two), Err(SyncError::Conflicting));
    assert!(g.phone.conflicting());
}

/// [SH-01] A reader has the key that everything is sealed with, so sealing alone must prove nothing.
#[test]
fn having_the_key_does_not_make_a_writer() {
    let mut g = group();
    let reader = join(&mut g.mac, &mut g.messages, Role::Read, History::All);
    let (state, s) = g.list();
    let body = |device: Digest| {
        let h = Header { group: s.group, state, device, count: 1, previous: None, seen: vec![] };
        let changes = encode_changes([(ITEM, &[][..], Some(&b"forged"[..]))].into_iter());
        let key = Package::decode(Envelope::read(g.messages.iter().rfind(|m| {
            let e = Envelope::read(m).unwrap();
            e.kind == Kind::Package && Package::decode(e.body).unwrap().to == reader.device().public().id()
        }).unwrap()).unwrap().body).unwrap().open(&reader.device().open).unwrap();
        h.seal(RNG, &commit_key(&key[&3], &h.group, 3), &changes).unwrap()
    };
    let own = envelope(Kind::Commit, &body(reader.device().public().id()), Some(&reader.device().sign)).unwrap();
    let own_again = own.clone();
    let borrowed = envelope(Kind::Commit, &body(g.phone.device().public().id()), Some(&reader.device().sign)).unwrap();
    for m in [own, borrowed] {
        assert_eq!(g.mac.receive(&m), Err(SyncError::Refused));
    }
    // Being made a writer later does not make what was signed as a reader count.
    let all = g.mac.members().unwrap().map(|(_, m)| (m.keys.clone(), Role::Manage)).collect();
    for m in g.mac.change(RNG, all, History::All).unwrap() {
        g.mac.receive(&m).unwrap();
    }
    assert_eq!(g.mac.receive(&own_again), Err(SyncError::Refused));
}

#[test]
fn a_commit_must_follow_the_last_one_of_its_device() {
    let mut g = group();
    let first = g.signed(&g.header(), &g.phone);
    let digest = Envelope::read(&first).unwrap().digest;
    g.mac.receive(&first).unwrap();
    let second = Header { count: 2, previous: Some(digest), ..g.header() };
    let itself = Mark { device: second.device, count: 1, last: digest };
    let mut with_itself = second.seen.clone();
    with_itself.push(itself);
    with_itself.sort_by_key(|m| m.device);
    for (h, expected) in [
        (Header { previous: Some(Digest([7; 32])), ..second.clone() }, SyncError::Conflicting),
        (Header { count: 3, ..second.clone() }, SyncError::Missing),
        (Header { count: 1, previous: None, ..second.clone() }, SyncError::Conflicting),
        (Header { seen: with_itself, ..second.clone() }, SyncError::Refused),
        (Header { state: Digest([7; 32]), ..second.clone() }, SyncError::Missing),
        (Header { group: Digest([7; 32]), ..second.clone() }, SyncError::Refused),
    ] {
        let m = g.signed(&h, &g.phone);
        assert_eq!(g.mac.receive(&m), Err(expected));
    }
    let m = g.signed(&second, &g.phone);
    assert_eq!(g.mac.receive(&m), Ok(Received::New));
}

/// A device that has written under a new list does not go back to an old one, whose key others still have.
#[test]
fn nobody_goes_back_to_an_earlier_list() {
    let mut g = group();
    let (old_state, _) = g.list();
    let list: Vec<_> = g.mac.members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect();
    let mut change = g.mac.change(RNG, list, History::All).unwrap();
    for m in &change {
        g.mac.receive(m).unwrap();
        g.phone.receive(m).unwrap();
    }
    let new = g.phone.commit(RNG, &[Edit { item: ITEM, replaces: vec![], content: None }]).unwrap();
    g.mac.receive(&new).unwrap();
    let h = Header { state: old_state, count: 2, previous: Some(Envelope::read(&new).unwrap().digest), ..g.header() };
    let m = g.signed(&h, &g.phone);
    assert_eq!(g.mac.receive(&m), Err(SyncError::Refused));
    g.messages.append(&mut change);
}

/// Only the keys that the signed lists name are taken, and all that a device should have must be there.
#[test]
fn false_or_missing_keys_are_refused() {
    let mut g = group();
    let next = sign(&State { check: epoch_check(&g.key(), &g.next().group, 3), ..g.next() }, &g.mac);
    g.phone.receive(&next).unwrap();
    let (group, state) = (g.next().group, Envelope::read(&next).unwrap().digest);
    let (right, wrong) = (g.key(), Key::generate(RNG).unwrap());
    let to = g.phone.device().public().clone();
    for keys in [vec![(3, &wrong)], vec![], vec![(2, &right)], vec![(2, &wrong), (3, &right)], vec![(3, &right), (4, &right)]] {
        let m = Package::seal(RNG, (group, state), &to, keys.into_iter()).unwrap();
        assert_eq!(g.phone.receive(&m), Err(SyncError::Refused));
    }
    let m = Package::seal(RNG, (group, state), &to, [(3, &right)].into_iter()).unwrap();
    assert_eq!(g.phone.receive(&m), Ok(Received::New));

    // A new device that should see the past is not told that there is none.
    let device = Device::generate(RNG).unwrap();
    let keys = device.public().clone();
    let (at, s) = g.list();
    let mut new = Replica::empty(device, s.group, at);
    g.messages.iter().for_each(|m| assert!(new.receive(m).is_ok()));
    let mut s = g.next();
    s.members.insert(keys.id(), Member { keys: keys.clone(), role: Role::Write, since: 1 });
    let list = sign(&s, &g.mac);
    new.receive(&list).unwrap();
    let m = Package::seal(RNG, (group, Envelope::read(&list).unwrap().digest), &keys, [(3, &right)].into_iter()).unwrap();
    assert_eq!(new.receive(&m), Err(SyncError::Refused));
}

/// Until the list from the code has come, a joining device shows and signs nothing, however well it is signed.
#[test]
fn nothing_counts_before_the_list_from_the_code() {
    let g = group();
    let mut new = Replica::empty(Device::generate(RNG).unwrap(), g.list().1.group, g.list().0);
    for m in &g.messages {
        new.receive(m).unwrap();
        if Envelope::read(m).unwrap().digest == g.list().0 {
            break;
        }
        assert!(!new.joined() && new.items().is_err() && new.role().is_err());
    }
    assert!(new.joined());
}

/// Whoever has the secret of the code can write a reply, but only the one that the code names is taken.
#[test]
fn a_reply_with_another_group_is_refused() {
    let g = group();
    let (one, two) = (g.mac.invite(RNG).unwrap(), group().mac.invite(RNG).unwrap());
    let mut code = one.code();
    let (joining, _) = Joining::begin(RNG, &code).unwrap();
    // The secret of the first, with what the second would say.
    let forged = {
        code[33..].copy_from_slice(&two.code()[33..]);
        let (_, request) = Joining::begin(RNG, &code).unwrap();
        two.with_secret_of(&one).answer(RNG, &request).unwrap().1
    };
    assert_eq!(joining.finish(&forged).err(), Some(SyncError::Refused));
}

/// What anybody can check from the outside: the server gets no name, no content and no count of items.
#[test]
fn the_server_sees_no_plaintext() {
    let g = group();
    let text = "a very recognisable secret";
    let m = g.mac.commit(RNG, &[Edit { item: ItemId([0xab; 16]), replaces: vec![], content: Some(text.as_bytes()) }]).unwrap();
    for part in [text.as_bytes(), &[0xab; 16], &g.key] {
        for m in g.messages.iter().chain([&m]) {
            assert!(!m.windows(part.len()).any(|w| w == part));
        }
    }
    let members: BTreeMap<_, _> = g.mac.members().unwrap().collect();
    assert_eq!(members.len(), 2);
}

/// Whoever opens the box can add a device, and must not be able to throw out the others or hide it.
#[test]
fn a_spare_adds_devices_and_does_nothing_else() {
    let with_spare = || {
        let mut g = group();
        let spare = Device::generate(RNG).unwrap();
        let mut list: Vec<_> = g.mac.members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect();
        list.push((spare.public().clone(), Role::Spare));
        for m in g.mac.change(RNG, list, History::All).unwrap() {
            g.mac.receive(&m).unwrap();
            g.phone.receive(&m).unwrap();
            g.messages.push(m);
        }
        let mut spare = Replica::empty(spare, g.mac.group(), g.mac.start().unwrap());
        g.messages.iter().for_each(|m| assert!(spare.receive(m).is_ok()));
        (g, spare)
    };
    type Break = fn(&mut State, Digest, Member);
    let wrong: [(Break, bool); 7] = [
        (|_, _, _| (), true),
        (|s, phone, _| _ = s.members.remove(&phone), false),
        (|s, _, _| _ = s.members.remove(&s.author), false),
        (|s, phone, _| s.members.get_mut(&phone).unwrap().role = Role::Manage, false),
        (|s, _, _| s.members.get_mut(&s.author).unwrap().role = Role::Manage, false),
        (|s, _, new| _ = s.members.insert(new.keys.id(), new), true),
        (|s, _, new| _ = s.members.insert(new.keys.id(), Member { role: Role::Spare, ..new }), false),
    ];
    for (i, (change, right)) in wrong.into_iter().enumerate() {
        let (mut g, spare) = with_spare();
        let phone = g.phone.me();
        let new = Member { keys: Device::generate(RNG).unwrap().public().clone(), role: Role::Manage, since: 1 };
        let mut s = State { number: 4, author: spare.me(), ..g.next() };
        change(&mut s, phone, new.clone());
        let m = sign(&s, &spare);
        for to in [&mut g.mac, &mut g.phone] {
            assert_eq!(to.receive(&m), if right { Ok(Received::New) } else { Err(SyncError::Refused) }, "case {i}");
            assert_eq!(to.came_alone(&new.keys.id()), i == 5);
            assert!(!to.came_alone(&phone) && !to.conflicting());
        }
    }
    let (_, spare) = with_spare();
    assert!(spare.commit(RNG, &[Edit { item: ITEM, replaces: vec![], content: Some(b"x") }]) == Err(SyncError::NotAllowed));
    assert!(spare.invite(RNG).is_err());
}

/// Who was away believes only the note of a device that manages the others, and only what bears it out.
#[test]
fn a_false_note_brings_nobody_up_to_date() {
    use crate::tidy::{Kept, place};
    let start = || {
        let mut g = group();
        let m = g.phone.commit(RNG, &[Edit { item: ItemId([2; 16]), replaces: vec![], content: Some(b"two") }]).unwrap();
        for r in [&mut g.mac, &mut g.phone] {
            r.receive(&m).unwrap();
        }
        g.messages.push(m);
        g
    };
    let after = |g: &Group, by: &Replica, change: &dyn Fn(&mut Kept)| {
        let mut kept = by.live(|_| false).unwrap();
        change(&mut kept);
        let note = by.commit(RNG, &[Edit { item: place(&by.group()), replaces: vec![], content: Some(&kept.encode()) }]).unwrap();
        let all = || g.messages.iter().chain([&note]).map(|m| &m[..]);
        Replica::rebuild(g.phone.device().again().unwrap(), by.group(), g.list().0, all(), [].into_iter())
    };
    let g = start();
    let new = after(&g, &g.mac, &|_| {}).unwrap();
    assert_eq!(new.items().unwrap().count(), 2);

    assert_eq!(after(&g, &g.phone, &|_| {}).err(), Some(SyncError::Refused), "it may write, and no more");
    type Lie<'a> = &'a dyn Fn(&mut Kept);
    let false_ones: [(Lie<'_>, SyncError); 6] = [
        // A version that the commit does not have.
        (&|k| _ = k.commits.values_mut().next().unwrap().indices.insert(7), SyncError::Refused),
        // Something that the server should have, and does not.
        (&|k| { let (_, one) = k.commits.pop_first().unwrap(); k.commits.insert(Digest([7; 32]), one); }, SyncError::Missing),
        // Two commits, each in the name of the other's author.
        (&|k| {
            let mut all: Vec<_> = std::mem::take(&mut k.commits).into_iter().collect();
            let (a, b) = all.split_at_mut(1);
            std::mem::swap(&mut a[0].1, &mut b[0].1);
            k.commits = all.into_iter().collect();
        }, SyncError::Refused),
        // A list that does not exist, a device that never was, and one that is left out.
        (&|k| k.lists.values_mut().for_each(|n| *n = 9), SyncError::Refused),
        (&|k| _ = k.lists.insert(Digest([7; 32]), 1), SyncError::Refused),
        (&|k| _ = k.lists.pop_first(), SyncError::Refused),
    ];
    for (i, (change, says)) in false_ones.into_iter().enumerate() {
        assert_eq!(after(&g, &g.mac, change).err(), Some(says), "{i}");
    }

    // Who has seen everything takes such a commit, as it takes any, but throws nothing away for it.
    let mut g = start();
    let mut kept = g.mac.live(|_| false).unwrap();
    kept.commits.pop_first();
    let note = g.mac.commit(RNG, &[Edit { item: place(&g.mac.group()), replaces: vec![], content: Some(&kept.encode()) }]).unwrap();
    g.phone.receive(&note).unwrap();
    assert_eq!(g.phone.items().unwrap().count(), 2);
    assert_eq!(g.phone.needed().len(), 3, "both items, and the note itself");
}
