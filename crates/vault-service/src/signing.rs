//! SSH keys and the rules that let them sign without a question.

use super::*;
use vault_format::{Allows, Rule};
use vault_use::rule::{Uses, lasts};
use vault_use::ssh::{self, Asked, ForGit, Signer};

/// What became of a request to the SSH agent. Part of the interface: numbers are never reused.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u64)]
pub(crate) enum Signed {
    /// Only asked which keys there are.
    Listed = 0,
    Yes = 1,
    /// Something else than a signature for git, such as a login.
    NotForGit = 2,
    NoRule = 3,
    /// The rule has no use left in this hour.
    TooMany = 4,
    NotUnderstood = 5,
    /// The rule has ended.
    Ended = 15,
}

/// The first item that has this key and a rule for it, for each key once. With its title. One whose rule has
/// ended comes last, but it does come: the owner reads then why nothing was signed.
fn signers(vault: &Vault<Store, Checkpoints>, s: &Session, barred: &[ItemId]) -> Outcome<Vec<(Signer, Rule, String)>> {
    let mut all: Vec<(Signer, Rule, String)> = Vec::new();
    each_item(vault, s, |item, _, p| {
        if !barred.contains(&item)
            && let (Some(rule), Some(signer)) = (p.rules.iter().find(|r| r.allows == Allows::SignGit), signer(&p))
        {
            all.push((signer, rule.clone(), p.title.clone()));
        }
    })?;
    let now = unix_time();
    all.sort_by_key(|(_, rule, _)| !lasts(rule, now));
    let mut seen = Vec::new();
    all.retain(|(k, ..)| !seen.contains(&k.key()) && { seen.push(k.key()); true });
    Ok(all)
}

/// The key in an item, if it is one that we can use.
pub(crate) fn signer(p: &ItemPayload) -> Option<Signer> {
    if p.kind == ItemKind::SshKey { Signer::read(&p.secret) } else { None }
}

/// Reads one message to the SSH agent and answers it. A key without a rule is as unknown as one we lack.
pub(crate) fn answer(vault: &Vault<Store, Checkpoints>, s: &Session, barred: &[ItemId], uses: &Mutex<Uses>, now: u64, message: &[u8]) -> Outcome<Reply> {
    let (reply, result, rule) = match Asked::read(message) {
        None => (ssh::REFUSED.to_vec(), Signed::NotUnderstood, None),
        Some(Asked::Keys) => {
            let keys: Vec<_> = signers(vault, s, barred)?.iter().map(|(k, ..)| k.key()).collect();
            (ssh::keys(&keys), Signed::Listed, None)
        }
        Some(Asked::Signature { key, data }) => match signers(vault, s, barred)?.into_iter().find(|(k, ..)| k.key() == key) {
            None => (ssh::REFUSED.to_vec(), Signed::NoRule, None),
            Some((signer, rule, title)) => {
                let (reply, result) = match ForGit::read(data) {
                    None => (ssh::REFUSED.to_vec(), Signed::NotForGit),
                    Some(_) if !lasts(&rule, unix_time()) => (ssh::REFUSED.to_vec(), Signed::Ended),
                    Some(_) if !guard(uses).count(&rule, now) => (ssh::REFUSED.to_vec(), Signed::TooMany),
                    Some(data) => (signer.sign(&data), Signed::Yes),
                };
                (reply, result, Some((rule, title)))
            }
        },
    };
    wire::reply(3, reply.len() + 512, |w| {
        w.bytes(&reply).u64(result as u64);
        wire::used(w, rule.as_ref().map(|(r, title)| (r, &**title)));
    })
}

/// Whether an item could have it. Whether this one can is for `set_rule`.
pub(crate) fn is_usable(rule: &Rule) -> bool {
    rule.is_valid() && !matches!(&rule.allows, Allows::Http(h) if !vault_use::http::is_valid(h))
}

/// Puts a rule into an item, in place of the one with its id if there is one. The owner was just asked, so its
/// time starts now.
pub(crate) fn set_rule(p: &mut ItemPayload, id: Option<RuleId>, mut rule: Rule) -> Outcome<()> {
    if !is_usable(&rule) {
        return Err(Code::BadRule);
    }
    match &rule.allows {
        Allows::SignGit if signer(p).is_none() => return Err(Code::BadKey),
        // Two would only make it unclear which one counts.
        Allows::SignGit if p.rules.iter().any(|r| r.allows == Allows::SignGit && Some(r.id) != id) => return Err(Code::AlreadyExists),
        Allows::SignGit => {}
        Allows::Http(h) => _ = http::credential(p, h).ok_or(Code::BadCredential)?,
    }
    rule.until = Some(unix_time() + limits::RULE_LIFE);
    match id {
        None => {
            rule.id = RuleId(random(&OsEntropy)?);
            p.rules.push(rule);
        }
        Some(id) => {
            rule.id = id;
            *p.rules.iter_mut().find(|r| r.id == id).ok_or(Code::NotFound)? = rule;
        }
    }
    Ok(())
}
