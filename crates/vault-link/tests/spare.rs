//! Starting with the Secret Key and the password, with real vaults and files. Every secret is a dummy.

mod common;

use common::*;
use std::collections::HashMap;
use vault_crypto::SecretKey;
use vault_link::*;
use vault_sync::*;
use vault_types::VaultError;

/// The group and the boxes, as `sync/worker.js` has them.
#[derive(Default)]
struct Net {
    group: Server,
    boxes: HashMap<String, (String, String, Vec<u8>)>,
}

impl Net {
    fn call(&mut self, w: &Web) -> (u16, Vec<u8>) {
        if let Some(place) = w.path.strip_prefix("/v1/box/") {
            let who = digest(&w.pass);
            let kept = self.boxes.get(place);
            return match w.method {
                "GET" => kept.filter(|b| b.1 == who).map_or((404, vec![]), |b| (200, b.2.clone())),
                "PUT" if kept.is_none_or(|b| b.0 == who) => {
                    let Some(("x-fetch", fetch)) = &w.header else { panic!("who may get it?") };
                    assert!(w.body.len() < 4096);
                    self.boxes.insert(place.into(), (who, fetch.clone(), w.body.clone()));
                    (200, vec![])
                }
                "DELETE" if kept.is_some_and(|b| b.0 == who) => {
                    self.boxes.remove(place);
                    (204, vec![])
                }
                _ => (403, vec![]),
            };
        }
        let (group, at) = w.path.strip_prefix("/v1/").unwrap().split_once("?at=").unwrap();
        let (at, more) = at.split_at(at.find('&').unwrap_or(at.len()));
        let access = w.header.as_ref().map(|(_, a)| a.clone());
        let send = (w.method == "POST").then(|| Post { access, body: w.body.clone() });
        self.group.call(&Request { group: group.into(), at: at.parse().unwrap(), more: more.into(), pass: w.pass.clone(), send })
    }
}

fn key(code: &str) -> SecretKey {
    SecretKey::from_code(code).unwrap()
}

/// Until nothing is left to do, reading everything from disk again each time.
fn tend(mac: &mut Mac, net: &mut Net) -> SpareState {
    for _ in 0..20 {
        mac.sync(&mut net.group);
        let mut spares = Spares::open(&mac.folder(), &mac.vault, &mac.s).unwrap();
        let link = mac.link.as_mut().unwrap();
        let Some(ask) = spares.tend(link, &mut mac.vault, &mac.s, RNG).unwrap() else {
            if link.request().unwrap().send.is_some() {
                continue;
            }
            return spares.state(link).unwrap();
        };
        let (status, _) = net.call(&ask);
        spares.answered(&mac.vault, &mac.s, status).unwrap();
    }
    panic!("it never ends");
}

fn make(mac: &mut Mac, net: &mut Net) -> String {
    let secret = SecretKey::generate(RNG).unwrap();
    let code = secret.to_code().to_string();
    mac.sync(&mut net.group);
    let mut spares = Spares::open(&mac.folder(), &mac.vault, &mac.s).unwrap();
    let link = mac.link.as_ref().unwrap();
    spares.make(link, &mac.vault, &mac.s, RNG, secret, PASSWORD).unwrap();
    assert_eq!(spares.state(link).unwrap(), SpareState::Waiting);
    assert!(spares.secret(link).unwrap().is_none());
    assert_eq!(tend(mac, net), SpareState::Ready);
    let shown = Spares::open(&mac.folder(), &mac.vault, &mac.s).unwrap();
    assert_eq!(*shown.secret(mac.link.as_ref().unwrap()).unwrap().unwrap().to_code(), code);
    code
}

/// `stop` after so many answers from the server, as if the program had ended.
fn enter(new: &mut Mac, net: &mut Net, code: &str, password: &[u8], role: Role, stop: usize) -> Result<Outcome, SyncError> {
    let mut e = Entering::new(&new.folder(), role, key(code), password)?;
    for _ in 0..stop {
        let (status, body) = net.call(&e.request()?);
        match e.answered(&new.vault, &new.s, RNG, status, &body)? {
            Outcome::More => {}
            Outcome::Quiet => {
                new.link = Some(e.finish(&new.vault, &new.s)?);
                return Ok(Outcome::Quiet);
            }
            other => return Ok(other),
        }
    }
    Ok(Outcome::Later)
}

fn first() -> (Net, Mac, String) {
    let (mut net, mut mac) = (Net::default(), Mac::first());
    mac.set(A, &login("dummy one"));
    let code = make(&mut mac, &mut net);
    (net, mac, code)
}

const ALL: usize = 100;

#[test]
fn a_new_device_starts_when_all_others_are_lost() {
    let (mut net, mut mac, code) = first();
    mac.set(B, &login("dummy two"));
    mac.sync(&mut net.group);
    drop(mac);
    let mut new = Mac::new();
    assert_eq!(enter(&mut new, &mut net, &code, PASSWORD, Role::Manage, ALL), Ok(Outcome::Quiet));
    new.sync(&mut net.group);
    assert_eq!((new.secret(A), new.secret(B)), (Some("dummy one".into()), Some("dummy two".into())));
    let link = new.link.as_ref().unwrap();
    let r = link.replica();
    assert!(r.came_alone(&r.me()) && r.role() == Ok(Some(Role::Manage)));
    // It takes the place of the lost one, and the same Secret Key goes on being right.
    assert_eq!(tend(&mut new, &mut net), SpareState::Ready);
    let mut phone = Mac::new();
    assert_eq!(enter(&mut phone, &mut net, &code, PASSWORD, Role::Write, ALL), Ok(Outcome::Quiet));
    phone.sync(&mut net.group);
    phone.set(A, &login("dummy three"));
    phone.sync(&mut net.group);
    new.sync(&mut net.group);
    assert_eq!(new.secret(A).unwrap(), "dummy three");
    // A phone keeps nothing that lets others in.
    let kept = Spares::open(&phone.folder(), &phone.vault, &phone.s).unwrap();
    assert!(kept.secret(phone.link.as_ref().unwrap()).unwrap().is_none());
    assert_eq!(kept.state(phone.link.as_ref().unwrap()), Ok(SpareState::Elsewhere));
}

#[test]
fn both_the_key_and_the_password_must_be_right() {
    let (mut net, _mac, code) = first();
    let other = SecretKey::generate(RNG).unwrap().to_code().to_string();
    for (code, password) in [(&other[..], PASSWORD), (&code, b"dummy master passwore"), (&other, b"x")] {
        let mut new = Mac::new();
        let before = net.group.messages.len();
        assert_eq!(enter(&mut new, &mut net, code, password, Role::Manage, ALL), Ok(Outcome::Unknown));
        assert_eq!(net.group.messages.len(), before);
        assert!(matches!(Link::open(&new.folder(), &new.vault, &new.s), Ok(Opened::None)));
    }
    // A server that hands out the box to anyone helps nobody either.
    let mut e = Entering::new(&Mac::new().folder(), Role::Manage, key(&code), b"dummy wrong").unwrap();
    let (_, _, body) = net.boxes.values().next().unwrap().clone();
    let new = Mac::new();
    assert_eq!(e.answered(&new.vault, &new.s, RNG, 200, &body), Err(SyncError::Refused));
}

#[test]
fn a_box_changed_anywhere_is_refused() {
    let (net, _mac, code) = first();
    let body = net.boxes.values().next().unwrap().2.clone();
    let new = Mac::new();
    for i in (0..body.len()).step_by(37).chain([0, 1, 2, 3, body.len() - 1]) {
        let mut bad = body.clone();
        bad[i] ^= 1;
        let mut e = Entering::new(&new.folder(), Role::Manage, key(&code), PASSWORD).unwrap();
        assert!(e.answered(&new.vault, &new.s, RNG, 200, &bad).is_err(), "{i}");
    }
}

/// Whatever was reached, starting again ends with one new device, and nothing contradicts itself.
#[test]
fn a_stop_anywhere_leaves_nothing_behind() {
    for stop in 0..8 {
        let (mut net, mut mac, code) = first();
        let mut new = Mac::new();
        let done = enter(&mut new, &mut net, &code, PASSWORD, Role::Manage, stop).unwrap();
        if done != Outcome::Quiet {
            assert_eq!(enter(&mut new, &mut net, &code, PASSWORD, Role::Manage, ALL), Ok(Outcome::Quiet));
        }
        new.sync(&mut net.group);
        mac.sync(&mut net.group);
        for m in [&mac, &new] {
            let r = m.link.as_ref().unwrap().replica();
            assert_eq!(r.members().unwrap().count(), 3, "stopped after {stop}");
            assert!(!r.conflicting());
        }
        assert_eq!(new.secret(A).unwrap(), "dummy one");
        if done == Outcome::Quiet {
            assert!(stop > 3);
            return;
        }
    }
    panic!("it was never done");
}

#[test]
fn two_at_once_both_come_in() {
    let (mut net, mut mac, code) = first();
    let (mut a, mut b) = (Mac::new(), Mac::new());
    let mut ways = [&a, &b].map(|m| (Entering::new(&m.folder(), Role::Write, key(&code), PASSWORD).unwrap(), false));
    for _ in 0..20 {
        // Both ask before either is answered.
        let asked = ways.each_mut().map(|(e, done)| (!*done).then(|| e.request().unwrap()));
        for ((m, (e, done)), ask) in [&a, &b].into_iter().zip(&mut ways).zip(asked) {
            let Some(ask) = ask else { continue };
            let (status, body) = net.call(&ask);
            *done = e.answered(&m.vault, &m.s, RNG, status, &body).unwrap() == Outcome::Quiet;
        }
    }
    let [x, y] = ways.map(|(e, done)| (e, assert!(done)).0);
    a.link = Some(x.finish(&a.vault, &a.s).unwrap());
    b.link = Some(y.finish(&b.vault, &b.s).unwrap());
    for m in [&mut mac, &mut a, &mut b] {
        m.sync(&mut net.group);
        assert_eq!(m.link.as_ref().unwrap().replica().members().unwrap().count(), 4);
        assert!(!m.link.as_ref().unwrap().replica().conflicting());
        assert_eq!(m.secret(A).unwrap(), "dummy one");
    }
}

#[test]
fn a_server_that_shows_an_older_history_is_noticed() {
    let (mut net, mut mac, code) = first();
    let before = net.group.messages.len();
    mac.add(&mut net.group);
    assert_eq!(tend(&mut mac, &mut net), SpareState::Ready);
    net.group.messages.truncate(before);
    let mut new = Mac::new();
    assert_eq!(enter(&mut new, &mut net, &code, PASSWORD, Role::Manage, ALL), Err(SyncError::Missing));
    assert_eq!(net.group.messages.len(), before);
}

#[test]
fn a_new_secret_key_ends_the_old_one() {
    let (mut net, mut mac, old) = first();
    let new = make(&mut mac, &mut net);
    assert_eq!(net.boxes.len(), 1);
    assert_eq!(enter(&mut Mac::new(), &mut net, &old, PASSWORD, Role::Manage, ALL), Ok(Outcome::Unknown));
    assert_eq!(enter(&mut Mac::new(), &mut net, &new, PASSWORD, Role::Manage, ALL), Ok(Outcome::Quiet));
}

/// A lost Mac knows the Secret Key, so removing it ends that too, even if the server keeps the box.
#[test]
fn removing_a_device_that_managed_ends_the_secret_key() {
    let (mut net, mut lost, code) = first();
    let mut mac = Mac::new();
    enter(&mut mac, &mut net, &code, PASSWORD, Role::Manage, ALL).unwrap();
    assert_eq!(tend(&mut mac, &mut net), SpareState::Ready);
    lost.sync(&mut net.group);
    let id = lost.link.as_ref().unwrap().replica().me();
    let stolen = net.boxes.clone();
    let link = mac.link.as_mut().unwrap();
    let list = link.without(&id).unwrap().unwrap();
    link.change(&mut mac.vault, &mac.s, RNG, list, History::All).unwrap();
    assert_eq!(tend(&mut mac, &mut net), SpareState::None);
    assert!(net.boxes.is_empty());
    net.boxes = stolen;
    assert_eq!(enter(&mut Mac::new(), &mut net, &code, PASSWORD, Role::Manage, ALL), Ok(Outcome::Shut));
    // A phone knows nothing of it.
    let code = make(&mut mac, &mut net);
    let phone = mac.add(&mut net.group);
    let id = phone.link.as_ref().unwrap().replica().me();
    let link = mac.link.as_mut().unwrap();
    let list = link.without(&id).unwrap().unwrap();
    link.change(&mut mac.vault, &mac.s, RNG, list, History::All).unwrap();
    assert_eq!(tend(&mut mac, &mut net), SpareState::Ready);
    assert_eq!(enter(&mut Mac::new(), &mut net, &code, PASSWORD, Role::Manage, ALL), Ok(Outcome::Quiet));
}

#[test]
fn only_a_device_that_manages_makes_one() {
    let (mut net, mut mac, _) = first();
    let phone = mac.add(&mut net.group);
    let mut spares = Spares::open(&phone.folder(), &phone.vault, &phone.s).unwrap();
    let link = phone.link.as_ref().unwrap();
    let made = spares.make(link, &phone.vault, &phone.s, RNG, SecretKey::generate(RNG).unwrap(), PASSWORD);
    assert_eq!(made, Err(SyncError::NotAllowed));
}

#[test]
fn who_is_in_already_does_not_come_in_again() {
    let (mut net, _mac, code) = first();
    let mut other = Mac::first();
    other.sync(&mut Server::default());
    assert_eq!(enter(&mut other, &mut net, &code, PASSWORD, Role::Manage, ALL), Err(SyncError::Vault(VaultError::AlreadyExists)));
    other.restart();
}

#[test]
fn a_new_device_starts_also_when_old_changes_are_gone() {
    let (mut net, mut mac, code) = first();
    let mut p = login("dummy");
    for i in 0..25 {
        (p.secret, p.notes) = (format!("dummy {i}"), "x".repeat(20_000));
        mac.set(B, &p);
        mac.sync(&mut net.group);
    }
    assert!(net.group.base > 0);
    drop(mac);
    let mut new = Mac::new();
    assert_eq!(enter(&mut new, &mut net, &code, PASSWORD, Role::Manage, ALL), Ok(Outcome::Quiet));
    new.sync(&mut net.group);
    assert_eq!((new.secret(A).as_deref(), new.secret(B).as_deref()), (Some("dummy one"), Some("dummy 24")));
    assert_eq!(tend(&mut new, &mut net), SpareState::Ready);
}
