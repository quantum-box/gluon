//! Whole devices with their stored files and a server. With `GLUON_SYNC=127.0.0.1:8788` it is the real one,
//! started with `node sync/start.mjs`; otherwise one that behaves the same.

use std::collections::{BTreeMap, HashMap};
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

#[derive(Default)]
struct Server {
    real: Option<String>,
    messages: Vec<Vec<u8>>,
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
        Self { real: std::env::var("GLUON_SYNC").ok(), ..Self::default() }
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
                Some(_) => (200, self.messages.iter().skip(at).take(2).flat_map(|m| frame(m)).collect()),
            };
        };
        if !self.access.is_empty() && (may.is_none() || may == Some('r') || (post.access.is_some() && may != Some('m'))) {
            return (403, vec![]);
        }
        let new = unframe(&post.body);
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
    let (group, at, pass, size) = (&r.group, r.at, &*r.pass, body.len());
    write!(s, "{method} /v1/{group}?at={at} HTTP/1.1\r\nhost: sync\r\nconnection: close\r\nauthorization: Bearer {pass}\r\n{access}content-length: {size}\r\n\r\n").unwrap();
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
    messages: Vec<Vec<u8>>,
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
        self.messages.extend(self.client.fresh());
        self.record = self.client.record().unwrap().to_vec();
    }
    fn restart(&mut self) {
        self.client = Client::resume(&self.record, |at| self.messages.get(at as usize).cloned()).unwrap();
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
            self.restart();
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
            let sending = self.client.send(RNG, &self.vault, &plan)?;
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
    assert!(!mac.messages.contains(&first));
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
    let resume = |messages: Vec<Vec<u8>>| Client::resume(&mac.record, |at| messages.get(at as usize).cloned()).err();
    let mut m = mac.messages.clone();
    assert_eq!(resume(m.clone()), None);
    // Some more, from a moment before a crash.
    m.push(vec![1]);
    assert_eq!(resume(m.clone()), None);
    m.truncate(mac.messages.len() - 1);
    assert_eq!(resume(m.clone()), Some(SyncError::Missing));
    *m[0].last_mut().unwrap() ^= 1;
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
