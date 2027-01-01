//! Whole devices with their stored files and a server. With `GLUON_SYNC=127.0.0.1:8788` it is the real one,
//! started with `node sync/start.mjs`; otherwise one that behaves the same.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::io::{BufRead, Read, Write};
use vault_crypto::{Entropy, OsEntropy};
use vault_sync::*;
use vault_types::{ItemId, VaultError, VaultId};
use zeroize::Zeroizing;

const RNG: &dyn Entropy = &OsEntropy;
const A: ItemId = ItemId([1; 16]);
const B: ItemId = ItemId([2; 16]);

struct Vault(VaultId, u64, BTreeMap<ItemId, Vec<u8>>);

impl Local for Vault {
    fn vault(&self) -> VaultId {
        self.0
    }
    fn sequence(&self) -> u64 {
        self.1
    }
    fn items(&self) -> Result<Vec<ItemId>, VaultError> {
        Ok(self.2.keys().copied().collect())
    }
    fn read(&self, item: ItemId) -> Result<Zeroizing<Vec<u8>>, VaultError> {
        Ok(Zeroizing::new(self.2[&item].clone()))
    }
}

struct Server {
    real: Option<String>,
    /// Every one that there ever was.
    messages: Vec<Vec<u8>>,
    gone: BTreeSet<usize>,
    base: usize,
    able: BTreeSet<String>,
    max: usize,
    /// The digest of who may do what.
    access: HashMap<String, char>,
}

fn frame(m: &[u8]) -> Vec<u8> {
    [&(m.len() as u32).to_be_bytes()[..], m].concat()
}

fn unframe(mut b: &[u8]) -> Vec<Vec<u8>> {
    let mut all = vec![];
    while !b.is_empty() {
        let n = u32::from_be_bytes(b[..4].try_into().unwrap()) as usize;
        all.push(b[4..4 + n].to_vec());
        b = &b[4 + n..];
    }
    all
}

fn digest(pass: &str) -> String {
    let bytes: Vec<u8> = (0..32).map(|i| u8::from_str_radix(&pass[2 * i..2 * i + 2], 16).unwrap()).collect();
    <sha2::Sha256 as sha2::Digest>::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

impl Server {
    fn new() -> Self {
        let real = std::env::var("GLUON_SYNC").ok();
        Self { real, messages: vec![], gone: BTreeSet::new(), base: 0, able: BTreeSet::new(), max: 256 * 1024 * 1024, access: HashMap::new() }
    }

    /// The places and the messages that are left from there on, as the real one gives them.
    fn rest(&self, at: usize, some: usize, more: &str) -> Vec<u8> {
        let left = (at..self.messages.len()).filter(|i| !self.gone.contains(i)).take(some);
        if more.is_empty() {
            return if at < self.base { vec![0, 0, 0, 3, 0xa5, 0, 1] } else { left.flat_map(|i| frame(&self.messages[i])).collect() };
        }
        assert_eq!(more, "&v=2");
        let numbers = |all: &[usize]| all.iter().flat_map(|n| (*n as u32).to_be_bytes()).collect::<Vec<_>>();
        let hex = |who: &String| (0..32).map(|i| u8::from_str_radix(&who[2 * i..2 * i + 2], 16).unwrap()).collect::<Vec<_>>();
        let able: Vec<_> = self.able.iter().filter(|who| self.access.contains_key(*who)).collect();
        let used = self.used();
        let mut all = [b"GLS2".to_vec(), numbers(&[self.base, self.messages.len(), used, self.max, able.len()])].concat();
        able.into_iter().for_each(|who| all.extend(hex(who)));
        left.for_each(|i| all.extend([numbers(&[i]), frame(&self.messages[i])].concat()));
        all
    }

    pub fn used(&self) -> usize {
        (0..self.messages.len()).filter(|i| !self.gone.contains(i)).map(|i| self.messages[i].len()).sum()
    }

    fn call(&mut self, r: &Request) -> (u16, Vec<u8>) {
        if let Some(real) = &self.real {
            return http(real, r);
        }
        let who = digest(&r.pass);
        let at = r.at as usize;
        let may = self.access.get(&who).copied();
        let Some(post) = &r.send else {
            return match may {
                None if self.access.is_empty() => (404, vec![]),
                None => (403, vec![]),
                // Never everything at once, so that this is tried too.
                Some(_) => {
                    if !r.more.is_empty() {
                        self.able.insert(who);
                    }
                    (200, self.rest(at, 2, &r.more))
                }
            };
        };
        if !self.access.is_empty() && (may.is_none() || may == Some('r') || (post.access.is_some() && may != Some('m'))) {
            return (403, vec![]);
        }
        if let Some(n) = r.more.strip_prefix("&keep=") {
            let n: usize = n.parse().unwrap();
            let (places, rest) = post.body.split_at(4 * n);
            let new = unframe(rest);
            assert_eq!(new.len(), 1);
            if at != self.messages.len() {
                return (if self.messages.get(at) == new.first() { 200 } else { 409 }, vec![]);
            }
            let keep: Vec<usize> = places.chunks(4).map(|p| u32::from_be_bytes(p.try_into().unwrap()) as usize).collect();
            let commit = |m: &[u8]| m.starts_with(&[0xa5, 0, 0, 1, 1, 2, 2]);
            self.gone.extend((0..at).filter(|i| commit(&self.messages[*i]) && !keep.contains(i)));
            self.base = at;
            self.messages.extend(new);
            return (200, vec![]);
        }
        let new = unframe(&post.body);
        if self.used() + new.iter().map(Vec::len).sum::<usize>() > self.max {
            return (507, vec![]);
        }
        if at != self.messages.len() {
            let again = self.messages.get(at..at + new.len()).is_some_and(|kept| kept == new);
            return (if again { 200 } else { 409 }, vec![]);
        }
        self.messages.extend(new);
        if let Some(list) = &post.access {
            self.access = list.split(',').map(|one| (one[2..].into(), one.chars().next().unwrap())).collect();
        }
        (200, vec![])
    }
}

fn http(server: &str, r: &Request) -> (u16, Vec<u8>) {
    let mut s = std::net::TcpStream::connect(server).unwrap();
    let (method, body) = r.send.as_ref().map_or(("GET", &[][..]), |p| ("POST", &p.body[..]));
    let access = r.send.as_ref().and_then(|p| p.access.as_ref()).map_or(String::new(), |a| format!("x-access: {a}\r\n"));
    // As if from many addresses, since the server takes only so many requests from each.
    static ASKED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
    let from = ASKED.fetch_add(1, std::sync::atomic::Ordering::Relaxed) / 100;
    let (group, at, more, pass, size) = (&r.group, r.at, &r.more, &*r.pass, body.len());
    write!(s, "{method} /v1/{group}?at={at}{more} HTTP/1.1\r\nhost: sync\r\ncf-connecting-ip: test {from}\r\nconnection: close\r\nauthorization: Bearer {pass}\r\n{access}content-length: {size}\r\n\r\n").unwrap();
    s.write_all(body).unwrap();
    let mut r = std::io::BufReader::new(s);
    let mut line = || {
        let mut line = String::new();
        r.read_line(&mut line).unwrap();
        line.trim_end().to_lowercase()
    };
    let status = line()[9..12].parse().unwrap();
    let mut size = None;
    loop {
        match line() {
            l if l.is_empty() => break,
            l => size = l.strip_prefix("content-length: ").map(|n| n.parse().unwrap()).or(size),
        }
    }
    let mut body = vec![0; size.expect("a length")];
    r.read_exact(&mut body).unwrap();
    (status, body)
}

struct Mac {
    client: Client,
    vault: Vault,
    /// The two files.
    messages: Vec<Placed>,
    record: Vec<u8>,
}

impl Mac {
    fn new(client: Client, id: u8) -> Self {
        let mut m = Self { client, vault: Vault(VaultId([id; 16]), 1, BTreeMap::new()), messages: vec![], record: vec![] };
        m.store();
        m
    }
    fn first() -> Self {
        Self::new(Client::found(RNG, Device::generate(RNG).unwrap(), VaultId([1; 16])).unwrap(), 1)
    }
    fn store(&mut self) {
        self.write();
        if self.client.untidy() {
            let mut all = self.messages.clone().into_iter();
            self.client.shrink(|| all.next()).unwrap();
            self.write();
        }
    }
    fn write(&mut self) {
        if let Some(all) = self.client.whole() {
            self.messages = all;
        }
        for m in self.client.fresh() {
            let place = self.messages.last().map_or(0, |(place, _)| place + 1);
            self.messages.push((place, m));
        }
        self.record = self.client.record().unwrap().to_vec();
    }
    fn restart(&mut self) {
        let mut all = self.messages.clone().into_iter();
        self.client = Client::resume(&self.record, || all.next()).unwrap();
    }
    fn set(&mut self, item: ItemId, content: Option<&str>) {
        match content {
            Some(c) => _ = self.vault.2.insert(item, c.into()),
            None => _ = self.vault.2.remove(&item),
        }
        self.vault.1 += 1;
    }
    fn get(&self, item: ItemId) -> Option<&str> {
        self.vault.2.get(&item).map(|c| std::str::from_utf8(c).unwrap())
    }
    fn exchange(&mut self, server: &mut Server) -> Result<Outcome, SyncError> {
        let r = self.client.request().unwrap();
        let (status, body) = server.call(&r);
        let outcome = self.client.answered(&r, status, &body);
        self.store();
        outcome
    }
    /// Stops and starts again after every step.
    fn sync(&mut self, server: &mut Server) -> Result<(Outcome, Vec<ItemId>), SyncError> {
        loop {
            if !self.client.catching_up() {
                self.restart();
            }
            match self.exchange(server)? {
                Outcome::More => continue,
                Outcome::Quiet => {}
                other => return Ok((other, vec![])),
            }
            let plan = self.client.look(&self.vault)?;
            for (item, content) in &plan.bring {
                let content = content.as_ref().map(|c| String::from_utf8(c.to_vec()).unwrap());
                self.set(*item, content.as_deref());
            }
            let sending = self.client.full() && self.client.tidy(RNG, &|_| true)? || self.client.send(RNG, &self.vault, &plan)? || self.client.tidy(RNG, &|_| true)?;
            self.store();
            if !sending && plan.bring.is_empty() {
                return Ok((Outcome::Quiet, plan.conflicts));
            }
        }
    }
    fn list(&self) -> Vec<(PublicKeys, Role)> {
        self.client.replica().members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect()
    }
    fn add(&mut self, server: &mut Server, id: u8, role: Role) -> Self {
        self.sync(server).unwrap();
        let invitation = self.client.replica().invite(RNG).unwrap();
        let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
        let (applicant, reply) = invitation.answer(RNG, &request).unwrap();
        let (replica, _) = joining.finish(&reply).unwrap();
        let mut new = Self::new(Client::join(replica, VaultId([id; 16])), id);
        // It may ask before it is in the list.
        assert_eq!(new.sync(server).unwrap().0, Outcome::Shut);
        let mut list = self.list();
        list.push((applicant.keys, role));
        self.client.change(RNG, list, History::All).unwrap();
        self.store();
        self.sync(server).unwrap();
        new.sync(server).unwrap();
        new
    }
}

fn pair() -> (Server, Mac, Mac) {
    let mut s = Server::new();
    let mut mac = Mac::first();
    mac.set(A, Some("one"));
    let other = mac.add(&mut s, 2, Role::Write);
    (s, mac, other)
}

#[test]
fn a_new_device_gets_everything_and_both_go_on() {
    let (mut s, mut mac, mut other) = pair();
    assert_eq!(other.get(A), Some("one"));
    other.set(A, Some("two"));
    mac.set(B, Some("new"));
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(other.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!((mac.get(A), other.get(B)), (Some("two"), Some("new")));
}

#[test]
fn a_lost_answer_changes_nothing() {
    let (mut s, mut mac, mut other) = pair();
    let plan = {
        mac.set(A, Some("two"));
        mac.client.look(&mac.vault).unwrap()
    };
    assert!(mac.client.send(RNG, &mac.vault, &plan).unwrap());
    mac.store();
    assert_eq!(s.call(&mac.client.request().unwrap()).0, 200);
    // Another device goes on before this one has tried again.
    other.sync(&mut s).unwrap();
    other.set(B, Some("other"));
    other.sync(&mut s).unwrap();
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!((mac.get(B), other.get(A)), (Some("other"), Some("two")));
    assert!(!mac.client.replica().conflicting());
}

#[test]
fn who_comes_second_makes_a_new_message() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("mac"));
    let plan = mac.client.look(&mac.vault).unwrap();
    assert!(mac.client.send(RNG, &mac.vault, &plan).unwrap());
    mac.store();
    let first = unframe(&mac.client.request().unwrap().send.unwrap().body).remove(0);
    assert_eq!(mac.client.change(RNG, mac.list(), History::All), Err(SyncError::NotAllowed));
    other.set(A, Some("other"));
    other.sync(&mut s).unwrap();
    // Both changed the same item, and both stay.
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![A])));
    // The first one was made for what counted then, perhaps with a key that a removed device still has.
    assert!(!mac.messages.iter().any(|(_, m)| *m == first));
    assert_eq!(other.sync(&mut s), Ok((Outcome::Quiet, vec![A])));
    assert_eq!((mac.get(A), other.get(A)), (Some("mac"), Some("other")));
    let seen = mac.client.replica().items().unwrap().next().unwrap().1.iter().map(|v| v.id).collect();
    mac.client.choose(RNG, Edit { item: A, replaces: seen, content: Some(b"mac") }).unwrap();
    assert_eq!(mac.client.choose(RNG, Edit { item: A, replaces: vec![], content: None }), Err(SyncError::NotAllowed));
    mac.store();
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(other.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(other.get(A), Some("mac"));
}

#[test]
fn a_change_of_devices_that_comes_second_is_dropped() {
    let (mut s, mut mac, mut other) = pair();
    let alone = mac.list().into_iter().filter(|(_, r)| *r == Role::Manage).collect();
    mac.client.change(RNG, alone, History::All).unwrap();
    mac.store();
    other.set(B, Some("other"));
    other.sync(&mut s).unwrap();
    mac.sync(&mut s).unwrap();
    assert_eq!((mac.list().len(), mac.get(B)), (2, Some("other")));
}

#[test]
fn an_answer_to_an_earlier_request_is_not_taken() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(A, Some("two"));
    mac.sync(&mut s).unwrap();
    let early = other.client.request().unwrap();
    let (status, body) = s.call(&early);
    other.sync(&mut s).unwrap();
    assert_eq!(other.client.answered(&early, status, &body), Err(SyncError::Refused));
    assert!(other.client.fresh().is_empty());
}

#[test]
fn a_removed_device_is_shut_out() {
    let (mut s, mut mac, mut other) = pair();
    let alone = mac.list().into_iter().filter(|(_, r)| *r == Role::Manage).collect();
    mac.client.change(RNG, alone, History::All).unwrap();
    mac.store();
    mac.sync(&mut s).unwrap();
    assert_eq!(other.sync(&mut s).unwrap().0, Outcome::Shut);
}

#[test]
fn a_shorter_or_changed_file_is_noticed() {
    let (_, mac, _) = pair();
    let resume = |messages: Vec<Placed>| {
        let mut all = messages.into_iter();
        Client::resume(&mac.record, || all.next()).err()
    };
    let mut m = mac.messages.clone();
    assert_eq!(resume(m.clone()), None);
    // Some more, from a moment before a crash.
    m.push((m.len() as u64, vec![1]));
    assert_eq!(resume(m.clone()), None);
    m.truncate(mac.messages.len() - 1);
    assert_eq!(resume(m.clone()), Some(SyncError::Missing));
    *m[0].1.last_mut().unwrap() ^= 1;
    m.push(mac.messages.last().unwrap().clone());
    assert_eq!(resume(m), Some(SyncError::Refused));
}

/// Only with the server of the tests: what a device with real keys, or the server itself, could put there.
#[test]
fn rubbish_is_passed_over_and_a_conflict_waits_for_the_owner() {
    let (mut s, mut mac, mut other) = pair();
    if s.real.is_some() {
        return;
    }
    s.messages.push(b"rubbish".to_vec());
    other.sync(&mut s).unwrap();
    // Two messages with one number.
    let twice = |c: &[u8]| other.client.replica().commit(RNG, &[Edit { item: B, replaces: vec![], content: Some(c) }]).unwrap();
    s.messages.extend([twice(b"x"), twice(b"y")]);
    assert_eq!(mac.sync(&mut s), Err(SyncError::Conflicting));
    // Also after another start, and it does not go away by itself.
    assert_eq!(mac.sync(&mut s), Err(SyncError::Conflicting));
    mac.restart();
    assert!(mac.client.replica().conflicting());
    mac.client.settle();
    // What the owner has said is kept as well.
    mac.store();
    mac.restart();
    assert!(!mac.client.replica().conflicting());
    assert_eq!(mac.exchange(&mut s), Ok(Outcome::More));
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(mac.get(B), Some("x"));
    assert!(!mac.client.replica().conflicting());
}

#[test]
fn a_message_left_out_by_the_server_is_missed() {
    let (mut s, mut mac, mut other) = pair();
    if s.real.is_some() {
        return;
    }
    for c in ["two", "three"] {
        other.set(A, Some(c));
        other.sync(&mut s).unwrap();
    }
    let at = s.messages.len() - 2;
    s.messages.remove(at);
    assert_eq!(mac.sync(&mut s), Err(SyncError::Missing));
    assert_eq!(mac.get(A), Some("one"));
}

/// Edits of one item, each sent on its own, so that most of what the server has is of no use any more.
fn edit_often(mac: &mut Mac, s: &mut Server, times: usize) {
    for i in 0..times {
        mac.set(A, Some(&format!("{i:-<20000}")));
        mac.sync(s).unwrap();
    }
}

/// As a new device would find it, only with what the server still has.
fn whole_again(mac: &mut Mac, s: &mut Server, id: u8) {
    let new = mac.add(s, id, Role::Read);
    assert_eq!((new.get(A), new.get(B)), (mac.get(A), mac.get(B)));
}

#[test]
fn changing_the_same_again_and_again_does_not_fill_the_server() {
    let (mut s, mut mac, mut other) = pair();
    mac.set(B, Some("never changed"));
    mac.sync(&mut s).unwrap();
    let mut most = 0;
    for _ in 0..4 {
        edit_often(&mut mac, &mut s, 20);
        other.sync(&mut s).unwrap();
        most = most.max(mac.client.room().unwrap().used);
        assert_eq!((other.get(A), other.get(B)), (mac.get(A), Some("never changed")));
        // What is stored on each device stops growing too.
        for m in [&mac, &other] {
            assert!(m.messages.iter().map(|(_, m)| m.len()).sum::<usize>() < 500_000);
            assert!(m.client.base() > 0);
        }
    }
    assert!(most < 700_000, "{most}");
    whole_again(&mut mac, &mut s, 3);
}

/// A file is put away in pieces, each an item of its own that only ever comes and goes (docs/adr/0014-files.md).
#[test]
fn replacing_a_file_again_and_again_does_not_fill_the_server() {
    let piece = |round: u8, n: u8| ItemId([100 + n, round, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3]);
    // The old one goes before the new one comes, after it, or between the same two looks at the server.
    for way in 0..3 {
        let (mut s, mut mac, mut other) = pair();
        mac.set(B, Some("never changed"));
        mac.sync(&mut s).unwrap();
        let (mut most, mut sizes) = (0, vec![]);
        for round in 0..24 {
            let gone = |mac: &mut Mac| (0..3).for_each(|n| if round > 0 { mac.set(piece(round - 1, n), None) });
            if way != 1 {
                gone(&mut mac);
            }
            if way == 0 {
                mac.sync(&mut s).unwrap();
            }
            for n in 0..3 {
                mac.set(piece(round, n), Some(&format!("{round}{n}{}", "-".repeat(100_000))));
            }
            if way == 1 {
                mac.sync(&mut s).unwrap();
                gone(&mut mac);
            }
            mac.sync(&mut s).unwrap();
            other.sync(&mut s).unwrap();
            let used = mac.client.room().unwrap().used;
            most = most.max(used);
            sizes.push(used);
            assert!((0..3).all(|n| other.get(piece(round, n)) == mac.get(piece(round, n)) && mac.get(piece(round, n)).is_some()));
        }
        assert!(most < 2_500_000, "way {way}: {sizes:?}");
        let new = mac.add(&mut s, 3, Role::Read);
        assert_eq!(new.vault.2, mac.vault.2);
    }
}

#[test]
fn a_device_that_was_away_catches_up_over_what_is_gone() {
    let (mut s, mut mac, mut other) = pair();
    other.set(B, Some("from the other"));
    other.sync(&mut s).unwrap();
    // Changed there, and not sent before it was away.
    other.set(B, Some("changed while away"));
    mac.sync(&mut s).unwrap();
    for _ in 0..3 {
        edit_often(&mut mac, &mut s, 20);
    }
    assert!(other.client.base() == 0 && mac.client.base() > 0);
    assert_eq!(other.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(other.client.base(), mac.client.base());
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!((mac.get(A), mac.get(B)), (other.get(A), Some("changed while away")));
    // And again, from what it has now.
    edit_often(&mut mac, &mut s, 40);
    other.sync(&mut s).unwrap();
    assert_eq!(other.get(A), mac.get(A));
}

#[test]
fn what_was_changed_on_both_sides_of_a_gap_is_a_conflict_and_nothing_is_lost() {
    let (mut s, mut mac, mut other) = pair();
    other.set(A, Some("other"));
    edit_often(&mut mac, &mut s, 30);
    assert_eq!(other.sync(&mut s), Ok((Outcome::Quiet, vec![A])));
    assert_eq!(mac.sync(&mut s), Ok((Outcome::Quiet, vec![A])));
    assert_eq!(other.get(A), Some("other"));
    // A conflict outlives the next note as well.
    for i in 0..30 {
        mac.set(B, Some(&format!("{i:-<20000}")));
        mac.sync(&mut s).unwrap();
    }
    let new = mac.add(&mut s, 3, Role::Write);
    let versions = new.client.replica().items().unwrap().find(|(i, _)| **i == A).unwrap().1.len();
    assert_eq!(versions, 2);
}

/// The server has taken the message, its answer was lost, and then somebody else replaced and let go of it.
#[test]
fn a_message_that_came_in_and_is_gone_again_was_sent() {
    let (mut s, mut mac, mut other) = pair();
    other.set(A, Some("from the other"));
    let plan = other.client.look(&other.vault).unwrap();
    assert!(other.client.send(RNG, &other.vault, &plan).unwrap());
    other.store();
    assert_eq!(s.call(&other.client.request().unwrap()).0, 200);
    mac.sync(&mut s).unwrap();
    assert_eq!(mac.get(A), Some("from the other"));
    edit_often(&mut mac, &mut s, 40);
    assert!(mac.client.base() > 0);
    // No conflict: it was replaced by someone who had seen it.
    assert_eq!(other.sync(&mut s), Ok((Outcome::Quiet, vec![])));
    assert_eq!(other.get(A), mac.get(A));
}

#[test]
fn nothing_is_let_go_of_before_every_program_understands() {
    let (mut s, mut mac, mut other) = pair();
    if s.real.is_some() {
        return;
    }
    let old = digest(&other.client.request().unwrap().pass);
    s.able.remove(&old);
    edit_often(&mut mac, &mut s, 30);
    assert!(s.gone.is_empty());
    other.sync(&mut s).unwrap();
    mac.sync(&mut s).unwrap();
    assert!(!s.gone.is_empty());
}

#[test]
fn a_full_server_gets_room_again() {
    let (mut s, mut mac, mut other) = pair();
    if s.real.is_some() {
        return;
    }
    s.max = 600_000;
    let old = digest(&other.client.request().unwrap().pass);
    for i in 0..40 {
        s.able.remove(&old);
        mac.set(A, Some(&format!("{i:-<20000}")));
        if mac.sync(&mut s).unwrap().0 == Outcome::Full {
            break;
        }
    }
    assert!(mac.client.full() && s.gone.is_empty());
    // The other one is updated at last.
    other.sync(&mut s).unwrap();
    s.max = 600_000;
    let mut left = 5;
    while mac.exchange(&mut s).unwrap() != Outcome::Quiet || {
        let plan = mac.client.look(&mac.vault).unwrap();
        let sending = mac.client.full() && mac.client.tidy(RNG, &|_| true).unwrap() || mac.client.send(RNG, &mac.vault, &plan).unwrap();
        mac.store();
        sending
    } {
        left -= 1;
        assert!(left > -10, "it never ends");
    }
    other.sync(&mut s).unwrap();
    assert_eq!(other.get(A), mac.get(A));
    assert!(!s.gone.is_empty());
}

/// Only with the server of the tests: it leaves out more than the note allows, or shows another one.
#[test]
fn a_server_cannot_say_itself_what_is_of_no_use() {
    let (mut s, mut mac, mut other) = pair();
    if s.real.is_some() {
        return;
    }
    edit_often(&mut mac, &mut s, 1);
    mac.set(B, Some("x".repeat(20_000).as_str()));
    mac.sync(&mut s).unwrap();
    let b = s.messages.len() - 1;
    edit_often(&mut mac, &mut s, 20);
    let (base, gone) = (s.base, s.gone.clone());
    assert!(base > 0 && !gone.contains(&b));

    type Lie = Box<dyn Fn(&mut Server)>;
    let mut tries: Vec<(&str, SyncError, Lie)> = vec![
        ("one that counts is left out", SyncError::Missing, Box::new(move |s| _ = s.gone.insert(b))),
        ("a list is left out", SyncError::Refused, Box::new(|s| _ = s.gone.insert(3))),
        ("the note is another commit", SyncError::Refused, Box::new(move |s| s.base = b)),
        ("the note is not there", SyncError::Refused, Box::new(move |s| s.base = b + 1)),
        ("the note is changed", SyncError::Refused, Box::new(move |s| *s.messages[base].last_mut().unwrap() ^= 1)),
        ("one that counts is changed", SyncError::Missing, Box::new(move |s| *s.messages[b].last_mut().unwrap() ^= 1)),
        ("there is no note", SyncError::Missing, Box::new(|s| s.base = 0)),
    ];
    let messages = s.messages.clone();
    for (what, expected, lie) in &mut tries {
        lie(&mut s);
        let before = (other.messages.clone(), other.get(A).map(str::to_owned));
        assert_eq!(other.sync(&mut s).unwrap_err(), *expected, "{what}");
        assert!(before == (other.messages.clone(), other.get(A).map(str::to_owned)), "{what}");
        (s.messages, s.base, s.gone) = (messages.clone(), base, gone.clone());
    }
    other.sync(&mut s).unwrap();
    assert_eq!((other.get(A), other.get(B)), (mac.get(A), mac.get(B)));
}

#[test]
fn a_lost_answer_to_a_note_changes_nothing() {
    let (mut s, mut mac, mut other) = pair();
    let mut twice = 0;
    for i in 0..30 {
        mac.set(A, Some(&format!("{i:-<20000}")));
        loop {
            mac.restart();
            let r = mac.client.request().unwrap();
            if r.more.starts_with("&keep") {
                assert_eq!(s.call(&r).0, 200);
                twice += 1;
            }
            if mac.exchange(&mut s).unwrap() == Outcome::More {
                continue;
            }
            let plan = mac.client.look(&mac.vault).unwrap();
            let sending = mac.client.send(RNG, &mac.vault, &plan).unwrap() || mac.client.tidy(RNG, &|_| true).unwrap();
            mac.store();
            if !sending {
                break;
            }
        }
    }
    assert!(twice > 0);
    other.sync(&mut s).unwrap();
    assert_eq!(other.get(A), mac.get(A));
}
