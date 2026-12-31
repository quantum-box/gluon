//! Requests to servers under a rule. The caller names the rule and never sees the secret.

use super::*;
use vault_format::{Http, Rule};
use vault_use::http::{self, Header, Wanted};

/// What became of a request. Part of the interface: numbers are never reused, nor those of `Signed`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
enum Judged {
    Yes = 1,
    /// Or several with that name.
    NoRule = 3,
    TooMany = 4,
    NotInRule = 8,
    /// The rule has ended.
    Ended = 15,
}

/// The rules of that name, each with its item.
pub(crate) fn named(vault: &Vault<Store, Checkpoints>, s: &Session, barred: &[ItemId], name: &str) -> Outcome<Vec<(ItemPayload, Rule)>> {
    let mut found = Vec::new();
    each_item(vault, s, |item, _, p| {
        if barred.contains(&item) {
            return;
        }
        let rules: Vec<_> = p.rules.iter().filter(|r| r.name == name && matches!(r.allows, Allows::Http(_))).cloned().collect();
        match &rules[..] {
            [] => {}
            [one] => found.push((p, one.clone())),
            // Never made by us, and unclear whichever items they are in.
            [first, ..] => {
                let again = ItemPayload::new(p.kind, "");
                found.extend([(p, first.clone()), (again, first.clone())]);
            }
        }
    })?;
    Ok(found)
}

pub(crate) fn credential(p: &ItemPayload, h: &Http) -> Option<(Header, Vec<Zeroizing<String>>)> {
    // An SSH key or a note is not made to be sent anywhere.
    let made_for_it = matches!(p.kind, ItemKind::Login | ItemKind::ApiToken);
    // The caller learns whether an answer held the secret. If the server repeats what it is sent, that tells
    // which of many guesses was right.
    if made_for_it && password::is_unguessable(&p.secret, &[&p.username, &p.title, &h.host]) {
        http::credential(&h.auth, &p.username, &p.secret)
    } else {
        None
    }
}

pub(crate) fn prepare(vault: &Vault<Store, Checkpoints>, s: &Session, barred: &[ItemId], uses: &Mutex<Uses>, now: u64, name: &str, wanted: &Wanted<'_>) -> Outcome<Reply> {
    let found = named(vault, s, barred, name)?;
    let [(p, rule)] = &found[..] else { return answer(Judged::NoRule, None, None) };
    let Allows::Http(h) = &rule.allows else { return answer(Judged::NoRule, None, None) };
    if !vault_use::rule::lasts(rule, unix_time()) {
        return answer(Judged::Ended, Some((rule, &p.title)), None);
    }
    let (Some(url), Some((header, secrets))) = (http::judge(h, wanted), credential(p, h)) else {
        return answer(Judged::NotInRule, Some((rule, &p.title)), None);
    };
    // The last question, so that nothing refused uses anything up.
    if !guard(uses).count(rule, now) {
        return answer(Judged::TooMany, Some((rule, &p.title)), None);
    }
    answer(Judged::Yes, Some((rule, &p.title)), Some((url, wanted, header, secrets)))
}

/// Without holding the vault: a long answer takes a while, and a lock must never wait for it.
pub(crate) fn check(slot: &Mutex<Slot>, mut r: Request<'_>) -> Outcome<Reply> {
    r.tuple(3)?;
    let claimed = r.u64()?;
    let secrets = (0..r.array(2)?).map(|_| r.text(MESSAGE_MAX)).collect::<Outcome<Vec<_>>>()?;
    let texts = (0..r.array(MESSAGE_MAX)?).map(|_| r.anything()).collect::<Outcome<Vec<_>>>()?;
    r.end()?;
    // Without any, everything would pass.
    if secrets.is_empty() || secrets.contains(&"") {
        return Err(Code::BadRequest);
    }
    let held = texts.iter().any(|t| secrets.iter().any(|s| vault_use::echo::holds(t, s)));
    // Only now: after a lock nobody gets the answer.
    guard(slot).current(claimed)?;
    reply(1, 8, |w| _ = w.u64(held.into()))
}

type Send<'a> = (String, &'a Wanted<'a>, Header, Vec<Zeroizing<String>>);

fn answer(result: Judged, rule: Option<(&Rule, &str)>, send: Option<Send<'_>>) -> Outcome<Reply> {
    let room = send.iter().map(|(url, w, h, all)| {
        let theirs: usize = w.headers.iter().map(|(a, b)| a.len() + b.len() + 16).sum();
        url.len() + theirs + h.0.len() + h.1.len() + all.iter().map(|s| s.len() + 8).sum::<usize>() + 64
    });
    reply(3, 512 + rule.map_or(0, |(_, title)| title.len()) + room.sum::<usize>(), |w| {
        w.u64(result as u64);
        used(w, rule);
        w.array(send.iter().len());
        if let Some((url, wanted, (name, value), secrets)) = &send {
            w.array(3).text(url).array(wanted.headers.len() + 1);
            for (name, value) in &wanted.headers {
                w.array(2).text(name).text(value);
            }
            w.array(2).text(name).text(value).array(secrets.len());
            for s in secrets {
                w.text(s);
            }
        }
    })
}
