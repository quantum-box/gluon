//! What becomes of the items when the server loses what it kept.

mod common;

use common::*;
use vault_link::Link;
use vault_sync::*;

fn pair() -> (Server, Mac, Mac) {
    let mut server = Server::default();
    let mut mac = Mac::first();
    mac.set(A, &login("one"));
    let other = mac.add(&mut server);
    (server, mac, other)
}

/// Goes on until the server has nothing more to say.
fn outcome(mac: &mut Mac, server: &mut Server) -> Outcome {
    for _ in 0..10 {
        let link = mac.link.as_mut().unwrap();
        let r = link.request().unwrap();
        let (status, body) = server.call(&r);
        match link.answered(&mut mac.vault, &mac.s, &r, status, &body).unwrap() {
            Outcome::More => {}
            o => return o,
        }
    }
    panic!("it asks for ever");
}

#[test]
fn starting_afresh_keeps_every_item() {
    let (_, mut mac, mut other) = pair();
    // None of this had reached the server.
    mac.set(B, &login("only on the Mac"));
    other.set(C, &login("only on the other"));
    other.set(A, &login("changed on the other"));

    let mut server = Server::default();
    for m in [&mut mac, &mut other] {
        assert_eq!(outcome(m, &mut server), Outcome::Unknown);
        m.link = None;
        Link::leave(&m.folder()).unwrap();
    }
    mac.link = Some(Link::found(&mac.folder(), &mac.vault, &mac.s, RNG).unwrap());
    mac.add_to(&mut server, &mut other);
    let (there, here) = (other.sync(&mut server), mac.sync(&mut server));
    for m in [&mac, &other] {
        assert_eq!(m.vault.items(&m.s).unwrap(), [A, B, C]);
        assert_eq!((m.secret(B).as_deref(), m.secret(C).as_deref()), (Some("only on the Mac"), Some("only on the other")));
    }
    // Where they differ, each keeps its own until the owner chooses.
    assert_eq!((here.conflicts, there.conflicts), (vec![A], vec![A]));
    assert_eq!((mac.secret(A).as_deref(), other.secret(A).as_deref()), (Some("one"), Some("changed on the other")));
}

/// As after going back to an earlier copy of what the server had.
#[test]
fn losing_only_the_newest_is_noticed_too() {
    let (mut server, mut mac, _) = pair();
    let kept = server.messages.len();
    mac.set(A, &login("two"));
    mac.sync(&mut server);
    server.messages.truncate(kept);
    assert_eq!(outcome(&mut mac, &mut server), Outcome::Unknown);
    // Also with something to send.
    mac.set(B, &login("new"));
    assert!(mac.link.as_mut().unwrap().step(&mut mac.vault, &mac.s, RNG).unwrap().sending);
    assert_eq!(outcome(&mut mac, &mut server), Outcome::Unknown);
    assert_eq!((mac.secret(A).as_deref(), mac.secret(B).as_deref()), (Some("two"), Some("new")));
}
