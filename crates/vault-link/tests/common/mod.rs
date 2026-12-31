//! Real vaults with their files, and a server that behaves like `sync/worker.js`. Every secret is a dummy.
#![allow(dead_code)] // each test program uses its part

use std::collections::HashMap;
use std::path::PathBuf;
use vault_crypto::{Entropy, OsEntropy, random};
use vault_format::{ItemKind, ItemPayload};
use vault_link::{Link, Opened, Report};
use vault_platform::FileCheckpoint;
use vault_protocol::{Credential, Session, create};
use vault_store::Store;
use vault_sync::*;
use vault_types::*;

pub type Vault = vault_protocol::Vault<Store, FileCheckpoint>;

pub const RNG: &dyn Entropy = &OsEntropy;
pub const PASSWORD: &[u8] = b"dummy master password";

#[derive(Default)]
pub struct Server {
    pub messages: Vec<Vec<u8>>,
    pub access: HashMap<String, char>,
}

pub fn digest(pass: &str) -> String {
    let bytes: Vec<u8> = (0..32).map(|i| u8::from_str_radix(&pass[2 * i..2 * i + 2], 16).unwrap()).collect();
    vault_crypto::intent_digest(&bytes).iter().map(|b| format!("{b:02x}")).collect()
}

pub fn unframe(mut b: &[u8]) -> Vec<Vec<u8>> {
    let mut all = vec![];
    while !b.is_empty() {
        let n = u32::from_be_bytes(b[..4].try_into().unwrap()) as usize;
        all.push(b[4..4 + n].to_vec());
        b = &b[4 + n..];
    }
    all
}

impl Server {
    pub fn call(&mut self, r: &Request) -> (u16, Vec<u8>) {
        let may = self.access.get(&digest(&r.pass)).copied();
        let at = r.at as usize;
        if may.is_none() && !self.access.is_empty() {
            return (403, vec![]);
        }
        let Some(post) = &r.send else {
            if self.access.is_empty() || at > self.messages.len() {
                return (404, vec![]);
            }
            let rest = self.messages.iter().skip(at);
            return (200, rest.flat_map(|m| [&(m.len() as u32).to_be_bytes()[..], m].concat()).collect());
        };
        if at != self.messages.len() {
            return (409, vec![]);
        }
        self.messages.extend(unframe(&post.body));
        if let Some(list) = &post.access {
            self.access = list.split(',').map(|one| (one[2..].into(), one.chars().next().unwrap())).collect();
        }
        (200, vec![])
    }
}

pub struct Mac {
    pub home: tempfile::TempDir,
    pub vault: Vault,
    pub s: Session,
    pub link: Option<Link>,
}

impl Mac {
    pub fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let mut note = FileCheckpoint::new(home.path().join("note"));
        create(&home.path().join("vault.db"), &mut note, PASSWORD, &OsEntropy).unwrap();
        let mut vault = Vault::load(&home.path().join("vault.db"), note, Box::new(OsEntropy)).unwrap();
        let s = vault.unlock(Credential::Password(PASSWORD)).unwrap();
        Self { home, vault, s, link: None }
    }
    pub fn folder(&self) -> PathBuf {
        self.home.path().join("sync")
    }
    pub fn first() -> Self {
        let mut m = Self::new();
        m.link = Some(Link::found(&m.folder(), &m.vault, &m.s, RNG).unwrap());
        m
    }
    pub fn restart(&mut self) {
        self.link = None;
        let Opened::Link(link) = Link::open(&self.folder(), &self.vault, &self.s).unwrap() else { panic!("no link") };
        self.link = Some(*link);
    }
    /// Reads everything from disk again after every step.
    pub fn sync(&mut self, server: &mut Server) -> Report {
        let mut brought = 0;
        loop {
            self.restart();
            let link = self.link.as_mut().unwrap();
            let r = link.request().unwrap();
            let (status, body) = server.call(&r);
            match link.answered(&mut self.vault, &self.s, &r, status, &body).unwrap() {
                Outcome::More => continue,
                Outcome::Quiet => {}
                other => panic!("{other:?}"),
            }
            self.restart();
            let report = self.link.as_mut().unwrap().step(&mut self.vault, &self.s, RNG).unwrap();
            brought += report.brought;
            if !report.sending {
                return Report { brought, ..report };
            }
        }
    }
    pub fn add(&mut self, server: &mut Server) -> Self {
        let mut new = Self::new();
        self.add_to(server, &mut new);
        new
    }
    pub fn add_to(&mut self, server: &mut Server, new: &mut Self) {
        self.sync(server);
        let link = self.link.as_mut().unwrap();
        let invitation = link.replica().invite(RNG).unwrap();
        let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
        let (applicant, reply) = invitation.answer(RNG, &request).unwrap();
        let (replica, _) = joining.finish(&reply).unwrap();
        new.link = Some(Link::join(&new.folder(), &new.vault, &new.s, replica).unwrap());
        let mut list: Vec<_> = link.replica().members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect();
        list.push((applicant.keys, Role::Write));
        link.change(&mut self.vault, &self.s, RNG, list, History::All).unwrap();
        self.sync(server);
        new.sync(server);
    }
    pub fn set(&mut self, item: ItemId, p: &ItemPayload) {
        let base = self.vault.revision(&self.s, item).ok();
        self.vault.put(&self.s, RequestId(random(RNG).unwrap()), item, base, p).unwrap();
    }
    pub fn secret(&self, item: ItemId) -> Option<String> {
        self.vault.read(&self.s, item).ok().map(|(_, p)| p.secret.clone())
    }
}

pub const A: ItemId = ItemId([1; 16]);
pub const B: ItemId = ItemId([2; 16]);
pub const C: ItemId = ItemId([3; 16]);

pub fn login(secret: &str) -> ItemPayload {
    let mut p = ItemPayload::new(ItemKind::Login, "dummy title");
    p.secret = secret.into();
    p
}
