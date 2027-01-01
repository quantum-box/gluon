//! The own devices of one owner, each with a real vault.

mod common;

use common::*;
use std::collections::BTreeSet;
use std::fs;
use vault_crypto::{Key, OsEntropy, RecoverySecret};
use vault_format::{Allows, ItemPayload, Rule};
use vault_link::{Link, Opened, Report};
use vault_platform::FileCheckpoint;
use vault_protocol::{Credential, restore};
use vault_sync::*;
use vault_types::*;


fn pair() -> (Server, Mac, Mac) {
    let mut server = Server::default();
    let mut mac = Mac::first();
    mac.set(A, &login("one"));
    let other = mac.add(&mut server);
    assert_eq!(other.secret(A).as_deref(), Some("one"));
    (server, mac, other)
}

#[test]
fn changes_and_deletions_reach_the_other_vault() {
    let (mut server, mut mac, mut other) = pair();
    other.set(A, &login("two"));
    other.set(B, &login("new"));
    other.sync(&mut server);
    assert_eq!(mac.sync(&mut server), Report { brought: 2, ..Report::default() });
    assert_eq!((mac.secret(A).as_deref(), mac.secret(B).as_deref()), (Some("two"), Some("new")));
    let base = mac.vault.revision(&mac.s, A).unwrap();
    mac.vault.delete(&mac.s, RequestId([9; 16]), A, base).unwrap();
    mac.sync(&mut server);
    assert_eq!(other.sync(&mut server).brought, 1);
    assert_eq!(other.vault.items(&other.s).unwrap(), [B]);
    assert_eq!(mac.sync(&mut server), Report::default());
}

#[test]
fn many_items_arrive_in_few_steps() {
    let (mut server, mut mac) = (Server::default(), Mac::first());
    let many: Vec<_> = (0..1200).map(|n| login(&n.to_string())).collect();
    mac.vault.add_all(&mac.s, RequestId([1; 16]), &many).unwrap();
    let other = mac.add(&mut server);
    assert_eq!(other.vault.items(&other.s).unwrap(), mac.vault.items(&mac.s).unwrap());
    assert!(other.vault.sequence(&other.s).unwrap() < 10);
}

#[test]
fn both_versions_stay_until_the_owner_chooses() {
    let (mut server, mut mac, mut other) = pair();
    mac.set(A, &login("mac"));
    other.set(A, &login("other"));
    mac.sync(&mut server);
    assert_eq!(other.sync(&mut server).conflicts, [A]);
    assert_eq!(mac.sync(&mut server).conflicts, [A]);
    assert_eq!((mac.secret(A).as_deref(), other.secret(A).as_deref()), (Some("mac"), Some("other")));

    let link = mac.link.as_mut().unwrap();
    let choices = link.choices(A).unwrap();
    let seen: Vec<_> = choices.iter().map(|c| c.id).collect();
    let wanted = choices.iter().find(|c| c.content.as_ref().unwrap().as_ref().unwrap().secret == "other").unwrap().id;
    link.choose(&mut mac.vault, &mac.s, RNG, A, &seen, Some(wanted)).unwrap();
    assert_eq!(mac.sync(&mut server), Report { brought: 1, ..Report::default() });
    assert_eq!(other.sync(&mut server), Report::default());
    assert_eq!((mac.secret(A).as_deref(), other.secret(A).as_deref()), (Some("other"), Some("other")));
}

#[test]
fn the_owner_can_keep_the_one_in_the_vault() {
    let (mut server, mut mac, mut other) = pair();
    mac.set(A, &login("mac"));
    other.set(A, &login("other"));
    mac.sync(&mut server);
    other.sync(&mut server);
    mac.sync(&mut server);
    let link = mac.link.as_mut().unwrap();
    let seen: Vec<_> = link.choices(A).unwrap().iter().map(|c| c.id).collect();
    link.choose(&mut mac.vault, &mac.s, RNG, A, &seen, None).unwrap();
    assert_eq!(mac.sync(&mut server), Report::default());
    assert_eq!(other.sync(&mut server).brought, 1);
    assert_eq!(other.secret(A).as_deref(), Some("mac"));
}

/// What a program may do without asking is never decided on another device.
#[test]
fn rules_stay_on_the_device_where_they_were_allowed() {
    let (mut server, mut mac, mut other) = pair();
    let rule = |n| Rule { id: RuleId([n; 16]), name: "dummy".into(), per_hour: 1, allows: Allows::SignGit, until: None };
    let with = |secret, n| {
        let mut p = login(secret);
        p.rules.push(rule(n));
        p
    };
    mac.set(A, &with("one", 1));
    assert_eq!(mac.sync(&mut server), Report::default());
    let sent = server.messages.len();
    other.sync(&mut server);
    assert!(other.vault.read(&other.s, A).unwrap().1.rules.is_empty());
    other.set(A, &with("two", 2));
    other.sync(&mut server);
    assert!(server.messages.len() > sent);
    assert_eq!(mac.sync(&mut server).brought, 1);
    let (_, p) = mac.vault.read(&mac.s, A).unwrap();
    assert_eq!(p.secret, "two");
    assert!(p.rules == [rule(1)]);
}

/// All items have new names after that.
#[test]
fn a_vault_from_a_backup_joins_without_doubling_anything() {
    let (mut server, mut mac, mut other) = pair();
    let rule = Rule { id: RuleId([1; 16]), name: "dummy".into(), per_hour: 1, allows: Allows::SignGit, until: None };
    for n in 2..5 {
        mac.set(ItemId([n; 16]), &login("three times"));
    }
    mac.sync(&mut server);
    let (file, home) = (mac.home.path().join("backup"), tempfile::tempdir().unwrap());
    mac.vault.backup(&mac.s, &file, Credential::Password(PASSWORD)).unwrap();
    let mut note = FileCheckpoint::new(home.path().join("note"));
    let db = home.path().join("vault.db");
    restore(&file, Credential::Password(PASSWORD), None, &db, &mut note, PASSWORD, &OsEntropy).unwrap();
    let mut vault = Vault::load(&db, note, Box::new(OsEntropy)).unwrap();
    let s = vault.unlock(Credential::Password(PASSWORD)).unwrap();
    let mut new = Mac { home, vault, s, link: None };
    assert!(new.vault.items(&new.s).unwrap() != mac.vault.items(&mac.s).unwrap());
    let changed = *new.vault.items(&new.s).unwrap().iter().find(|i| new.secret(**i).as_deref() == Some("one")).unwrap();
    new.set(changed, &login("changed since"));
    let mut with = login("three times");
    with.rules.push(rule);
    let same: Vec<_> = new.vault.items(&new.s).unwrap().into_iter().filter(|i| *i != changed).collect();
    same.iter().for_each(|i| new.set(*i, &with));

    mac.add_to(&mut server, &mut new);
    other.sync(&mut server);
    mac.sync(&mut server);
    let all = mac.vault.items(&mac.s).unwrap();
    // The changed one is another item for all that anybody knows.
    assert_eq!(all, BTreeSet::from([A, B, ItemId([3; 16]), ItemId([4; 16]), changed]).into_iter().collect::<Vec<_>>());
    assert_eq!((&new.vault.items(&new.s).unwrap(), &other.vault.items(&other.s).unwrap()), (&all, &all));
    assert_eq!(new.vault.read(&new.s, B).unwrap().1.rules.len(), 1);
}

#[test]
fn what_is_the_same_on_both_sides_is_not_doubled() {
    let (mut server, mut mac, mut phone) = (Server::default(), Mac::first(), Mac::new());
    for m in [&mut mac, &mut phone] {
        m.set(A, &login("same"));
        m.set(B, &login("same too"));
    }
    phone.set(B, &login("changed on the phone"));
    mac.add_to(&mut server, &mut phone);
    let report = phone.sync(&mut server);
    assert_eq!((report.brought, report.conflicts), (0, vec![B]));
    assert_eq!(phone.vault.items(&phone.s).unwrap(), [A, B]);
}

#[test]
fn a_new_item_does_not_stop_a_change_that_makes_another_equal_to_it() {
    let (mut server, mut mac, mut other) = pair();
    let item = ItemId([1; 16]);
    mac.set(item, &login("one"));
    mac.sync(&mut server);
    other.sync(&mut server);
    other.set(item, &login("two"));
    other.sync(&mut server);
    mac.set(ItemId([2; 16]), &login("two")); // the same as what is about to arrive for the first item
    mac.sync(&mut server);
    other.sync(&mut server);
    for m in [&mac, &other] {
        assert_eq!(m.secret(item).as_deref(), Some("two"));
        assert_eq!(m.secret(ItemId([2; 16])).as_deref(), Some("two"));
    }
}

#[test]
fn new_keys_for_the_vault_end_the_link() {
    let (_, mut mac, _) = pair();
    mac.link = None;
    let (new, code) = mac.vault.prepare_rotation(&mac.s, Credential::Password(PASSWORD)).unwrap();
    let typed: Key<RecoverySecret> = Key::from_code(&code).unwrap();
    let password = b"another dummy password";
    assert!(mac.vault.rotate(&mac.s, new, &typed, password).unwrap());
    mac.s = mac.vault.unlock(Credential::Password(password)).unwrap();
    assert!(matches!(Link::open(&mac.folder(), &mac.vault, &mac.s), Ok(Opened::Outdated)));
    // It can start again, as another device.
    Link::found(&mac.folder(), &mac.vault, &mac.s, RNG).unwrap();
    mac.restart();
}

#[test]
fn a_link_is_neither_replaced_nor_opened_by_another_vault() {
    let (_, mac, other) = pair();
    let again = Link::found(&mac.folder(), &mac.vault, &mac.s, RNG);
    assert_eq!(again.err(), Some(SyncError::Vault(VaultError::AlreadyExists)));
    assert!(matches!(Link::open(&mac.folder(), &other.vault, &other.s), Ok(Opened::Outdated)));
    Link::leave(&mac.folder()).unwrap();
    assert!(matches!(Link::open(&mac.folder(), &mac.vault, &mac.s), Ok(Opened::None)));
}

#[test]
fn nothing_goes_on_after_a_lock() {
    let (_, mut mac, _) = pair();
    mac.vault.lock().unwrap();
    let link = mac.link.as_mut().unwrap();
    let expired = SyncError::Vault(VaultError::SessionExpired);
    assert_eq!(link.step(&mut mac.vault, &mac.s, RNG).err(), Some(expired));
    assert_eq!(link.request().err(), Some(SyncError::Vault(VaultError::Storage)), "what could not be saved is not sent");
}

/// Stopped between the messages and the record, or in the middle of a message.
#[test]
fn messages_without_a_record_come_again() {
    let (mut server, mut mac, mut other) = pair();
    let record = fs::read(mac.folder().join("record")).unwrap();
    other.set(A, &login("two"));
    other.sync(&mut server);
    mac.sync(&mut server);
    let messages = mac.folder().join("messages");
    let full = fs::read(&messages).unwrap();
    fs::write(mac.folder().join("record"), &record).unwrap();
    for cut in [0, 1, 100] {
        fs::write(&messages, &full[..full.len() - cut]).unwrap();
        fs::write(mac.folder().join("record"), &record).unwrap();
        assert_eq!(mac.sync(&mut server).conflicts, []);
        assert_eq!(fs::read(&messages).unwrap(), full);
    }
    other.set(A, &login("three"));
    other.sync(&mut server);
    mac.sync(&mut server);
    assert_eq!(mac.secret(A).as_deref(), Some("three"));
}

#[test]
fn damage_is_noticed() {
    let (_, mac, _) = pair();
    let open = || Link::open(&mac.folder(), &mac.vault, &mac.s).err();
    for (name, want) in [("record", SyncError::Vault(VaultError::IntegrityFailure)), ("messages", SyncError::Missing)] {
        let path = mac.folder().join(name);
        let good = fs::read(&path).unwrap();
        let mut bad = good.clone();
        if name == "record" { *bad.last_mut().unwrap() ^= 1 } else { bad.truncate(good.len() - 1) }
        fs::write(&path, bad).unwrap();
        assert_eq!(open(), Some(want), "{name}");
        fs::write(&path, good).unwrap();
    }
    assert_eq!(open(), None);
}

struct Raw(Vec<(ItemId, Vec<u8>)>);

impl Local for Raw {
    fn vault(&self) -> VaultId {
        VaultId([7; 16])
    }
    fn sequence(&self) -> u64 {
        1
    }
    fn items(&self) -> std::result::Result<Vec<ItemId>, VaultError> {
        Ok(self.0.iter().map(|(i, _)| *i).collect())
    }
    fn read(&self, item: ItemId) -> std::result::Result<zeroize::Zeroizing<Vec<u8>>, VaultError> {
        Ok(self.0.iter().find(|(i, _)| *i == item).unwrap().1.clone().into())
    }
}

fn content(schema: u64, p: &ItemPayload) -> Vec<u8> {
    let mut w = vault_format::cbor::Writer::default();
    w.array(2).u64(schema).bytes(&p.encode().unwrap());
    w.finish().to_vec()
}

/// From a later version, or from a device that somebody has taken over.
#[test]
fn what_cannot_be_read_is_left_out_and_told() {
    let mut with_rule = login("dummy");
    with_rule.rules.push(Rule { id: RuleId([1; 16]), name: "dummy".into(), per_hour: 1, allows: Allows::SignGit, until: None });
    let raw = Raw(vec![
        (ItemId([1; 16]), content(1, &login("good"))),
        (ItemId([2; 16]), content(2, &login("later"))),
        (ItemId([3; 16]), content(0, &login("trial"))),
        (ItemId([4; 16]), content(u64::MAX, &login("huge"))),
        (ItemId([5; 16]), content(1, &with_rule)),
        (ItemId([6; 16]), b"no such thing".to_vec()),
    ]);
    let mut server = Server::default();
    let mut client = Client::found(RNG, Device::generate(RNG).unwrap(), raw.vault()).unwrap();
    let mut exchange = |client: &mut Client| {
        while client.busy() {
            let r = client.request().unwrap();
            let (status, body) = server.call(&r);
            client.answered(&r, status, &body).unwrap();
        }
    };
    exchange(&mut client);
    let plan = client.look(&raw).unwrap();
    client.send(RNG, &raw, &plan).unwrap();
    exchange(&mut client);

    let mut mac = Mac::new();
    let invitation = client.replica().invite(RNG).unwrap();
    let (joining, request) = Joining::begin(RNG, &invitation.code()).unwrap();
    let (applicant, reply) = invitation.answer(RNG, &request).unwrap();
    mac.link = Some(Link::join(&mac.folder(), &mac.vault, &mac.s, joining.finish(&reply).unwrap().0).unwrap());
    let mut list: Vec<_> = client.replica().members().unwrap().map(|(_, m)| (m.keys.clone(), m.role)).collect();
    list.push((applicant.keys, Role::Write));
    client.change(RNG, list, History::All).unwrap();
    exchange(&mut client);

    let report = mac.sync(&mut server);
    assert_eq!(report.unusable, (2..7).map(|n| ItemId([n; 16])).collect::<Vec<_>>());
    assert_eq!((report.brought, report.sending), (1, false));
    assert_eq!(mac.vault.items(&mac.s).unwrap(), [A]);
}

/// The program ends at any moment while the stored messages are replaced by those that still count.
#[test]
fn letting_go_of_stored_messages_can_stop_anywhere() {
    let (mut server, mut mac, mut other) = pair();
    let files = |m: &Mac| {
        let mut all: Vec<_> = fs::read_dir(m.folder()).unwrap().map(|e| e.unwrap()).map(|e| (e.file_name(), fs::read(e.path()).unwrap())).collect();
        all.sort();
        all
    };
    let mut p = login("first");
    p.notes = "x".repeat(20_000);
    let mut replaced = 0;
    for i in 0..40 {
        p.secret = format!("{i}");
        mac.set(A, &p);
        let before = files(&other);
        mac.sync(&mut server);
        other.sync(&mut server);
        let after = files(&other);
        let messages = |all: &[(std::ffi::OsString, Vec<u8>)]| all.iter().find(|(n, _)| n.to_str().unwrap().starts_with("messages")).unwrap().clone();
        assert_eq!(after.iter().filter(|(n, _)| n.to_str().unwrap().starts_with("messages")).count(), 1);
        if messages(&before).0 == messages(&after).0 {
            continue;
        }
        replaced += 1;
        // The new messages are there, whole or in part, with the record from before.
        let (name, new) = messages(&after);
        for cut in [0, 1, new.len()] {
            after.iter().for_each(|(n, _)| fs::remove_file(other.folder().join(n)).unwrap());
            before.iter().for_each(|(n, b)| fs::write(other.folder().join(n), b).unwrap());
            fs::write(other.folder().join(&name), &new[..new.len() - cut]).unwrap();
            assert_eq!(other.sync(&mut server).conflicts, []);
            assert_eq!(messages(&files(&other)).0, name);
        }
        // The new record is there, and the old messages too.
        fs::write(other.folder().join(messages(&before).0), &messages(&before).1).unwrap();
        other.sync(&mut server);
        assert_eq!(files(&other).len(), after.len());
        assert_eq!(other.secret(A).as_deref(), Some(&*p.secret));
    }
    assert!(replaced > 1);
    Link::leave(&other.folder()).unwrap();
    assert!(files(&other).is_empty());
}
