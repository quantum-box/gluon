//! One device with all that it keeps for sharing, and the servers of every group.
#![allow(dead_code)] // each test program uses its part

use crate::common::*;
use std::collections::HashMap;
use vault_link::*;
use vault_sync::*;
use vault_types::*;

#[derive(Default)]
pub struct Servers(pub HashMap<String, Server>);

impl Servers {
    pub fn call(&mut self, r: &Request) -> (u16, Vec<u8>) {
        if !self.0.contains_key(&r.group) && r.send.as_ref().is_none_or(|p| p.access.is_none()) {
            return (404, vec![]);
        }
        self.0.entry(r.group.clone()).or_default().call(r)
    }
}

/// One device, with everything that it keeps for sharing.
pub struct Desk {
    pub mac: Mac,
    pub sharing: Sharing,
}

impl Desk {
    pub fn with(mac: Mac) -> Self {
        let sharing = Sharing::new(&mac.home.path().join("share"));
        Self { mac, sharing }
    }
    pub fn first() -> Self {
        Self::with(Mac::first())
    }

    /// One round for every group, read again from the disk.
    pub fn round(&mut self, servers: &mut Servers) -> Tended {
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
    /// What it gets, but not what it would send: that waits for the next round.
    pub fn round_without_sending(&mut self, servers: &mut Servers) {
        let before: HashMap<_, _> = servers.0.iter().map(|(g, s)| (g.clone(), s.messages.len())).collect();
        self.round(servers);
        assert!(servers.0.iter().all(|(g, s)| s.messages.len() == before[g]), "it had nothing to say");
    }
    pub fn restart(&mut self) {
        self.mac.restart();
        self.sharing = Sharing::new(&self.mac.home.path().join("share"));
    }
    pub fn share(&mut self, item: ItemId, with: Digest, role: Role) -> Digest {
        self.sharing.share(self.mac.link.as_ref().unwrap(), &self.mac.vault, &self.mac.s, RNG, item, with, role, false).unwrap()
    }
    pub fn own(&self) -> &Link {
        self.mac.link.as_ref().unwrap()
    }
    pub fn received(&self) -> Vec<Incoming> {
        self.sharing.received(self.own()).unwrap()
    }
    pub fn got(&self) -> Option<String> {
        self.mac.secret(self.received().first()?.item)
    }
    pub fn add(&mut self, servers: &mut Servers) -> Self {
        let group = hex(&self.own().replica().group());
        let new = self.mac.add(servers.0.entry(group).or_default());
        Self::with(new)
    }
    pub fn remove(&mut self, id: Digest) {
        let link = self.mac.link.as_mut().unwrap();
        let list = link.replica().members().unwrap().filter(|(i, _)| **i != id).map(|(_, m)| (m.keys.clone(), m.role)).collect();
        link.change(&mut self.mac.vault, &self.mac.s, RNG, list, History::All).unwrap();
    }
}

pub fn hex(d: &Digest) -> String {
    d.0.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn exchange(link: &mut Link, vault: &mut Vault, s: &vault_protocol::Session, servers: &mut Servers) {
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
pub fn settle(servers: &mut Servers, desks: &mut [&mut Desk]) {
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
pub fn meet(a: &mut Desk, b: &mut Desk) -> (Digest, Digest) {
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
