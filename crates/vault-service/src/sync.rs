//! The operations for sync. The network, the camera and the questions to the owner are the caller's.

use super::*;
use zeroize::Zeroize;
use vault_link::{Link, Opened};
use vault_sync::{Applicant, History, Invitation, Joining, Outcome as Answer, Replica, Role, SyncError, VersionId};

/// Everything between two operations. Nothing of it outlives a lock, except what the link has on disk.
#[derive(Default)]
pub(crate) struct Syncing {
    link: Option<Box<Link>>,
    asked: Option<vault_sync::Request>,
    invitation: Option<Invitation>,
    applicant: Option<Applicant>,
    joining: Option<Joining>,
    joined: Option<Replica>,
}

/// How many versions of one item the owner is shown.
const VERSIONS: usize = vault_sync::limits::REPLACES;

impl From<SyncError> for Code {
    fn from(e: SyncError) -> Self {
        match e {
            SyncError::Missing | SyncError::Refused => Self::SyncRefused,
            SyncError::Conflicting => Self::SyncConflicting,
            SyncError::Unsupported => Self::UnsupportedFormat,
            SyncError::NotAllowed => Self::SyncNotAllowed,
            SyncError::Vault(e) => e.into(),
        }
    }
}

fn role_number(role: Role) -> u64 {
    match role {
        Role::Read => 1,
        Role::Write => 2,
        Role::Manage => 3,
    }
}

fn outcome_number(o: Answer) -> u64 {
    match o {
        Answer::More => 0,
        Answer::Quiet => 1,
        Answer::Later => 2,
        Answer::Unknown => 3,
        Answer::Shut => 4,
        Answer::Full => 5,
    }
}

/// One bit for each part that is not the same, without telling what is in it.
fn differences(a: &ItemPayload, b: &ItemPayload) -> Outcome<u64> {
    let clear: [fn(&mut ItemPayload); 8] = [
        |p| p.title.zeroize(),
        |p| p.username.zeroize(),
        |p| p.secret.zeroize(),
        |p| p.totp = None,
        |p| p.urls.clear(),
        |p| p.notes.zeroize(),
        |p| p.fields.clear(),
        |p| p.passkeys.clear(),
    ];
    let only = |p: &ItemPayload, part: usize| {
        let mut p = ItemPayload::decode(p.schema(), &p.encode()?)?;
        (p.kind, p.rules) = (ItemKind::Note, vec![]);
        clear.iter().enumerate().filter(|(i, _)| *i != part).for_each(|(_, clear)| clear(&mut p));
        p.encode()
    };
    let mut found = if a.kind == b.kind { 0 } else { 256 };
    for part in 0..clear.len() {
        if *only(a, part)? != *only(b, part)? {
            found |= 1 << part;
        }
    }
    Ok(found)
}

fn items(w: &mut Writer, items: &[ItemId]) {
    w.array(items.len());
    for i in items {
        w.bytes(&i.0);
    }
}

impl Slot {
    /// For the session that `run` has checked. `count` is how many values the request has, with the session.
    pub(crate) fn sync(&mut self, op: Op, count: usize, mut r: Request<'_>) -> Outcome<Reply> {
        let expects = |n: usize| if count == n { Ok(()) } else { Err(Code::BadRequest) };
        let place = self.registry.current()?.ok_or(Code::NotFound)?;
        let folder = place_folder(&self.root, place).join("sync");
        let (_, session) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        let vault = self.vault.as_mut().ok_or(Code::NotFound)?;
        let sync = &mut self.sync;
        let done = || reply(0, 8, |_| ());

        if op == Op::SyncLeave {
            // Before anything is opened: it is also the way out when the files are damaged.
            expects(1)?;
            r.end()?;
            *sync = Syncing::default();
            Link::leave(&folder)?;
            return done();
        }
        let mut outdated = false;
        if sync.link.is_none() {
            match Link::open(&folder, vault, session)? {
                Opened::Link(link) => sync.link = Some(link),
                Opened::None => {}
                Opened::Outdated => outdated = true,
            }
        }
        match op {
            Op::SyncState => {
                expects(1)?;
                r.end()?;
                let Some(link) = &sync.link else {
                    return reply(3, 16, |w| _ = w.u64(if outdated { 3 } else { 0 }).array(0).u64(0));
                };
                let replica = link.replica();
                if !replica.joined() {
                    return reply(3, 16, |w| _ = w.u64(2).array(0).u64(0));
                }
                let me = replica.me();
                let members: Vec<_> = replica.members()?.collect();
                return reply(3, members.len() * 40, |w| {
                    w.u64(1).array(members.len());
                    for (id, m) in &members {
                        w.array(3).bytes(&id.0).u64(role_number(m.role)).u64((**id == me).into());
                    }
                    w.u64(replica.conflicting().into());
                });
            }
            Op::SyncFound => {
                expects(1)?;
                r.end()?;
                sync.link = Some(Box::new(Link::found(&folder, vault, session, &OsEntropy)?));
                return done();
            }
            Op::SyncJoin => {
                expects(2)?;
                let code = r.anything()?;
                r.end()?;
                if sync.link.is_some() {
                    return Err(Code::AlreadyExists);
                }
                sync.joined = None;
                let (joining, request) = Joining::begin(&OsEntropy, code)?;
                let places = joining.places();
                sync.joining = Some(joining);
                return reply(3, request.len() + 128, |w| _ = w.bytes(&request).text(&places.request).text(&places.reply));
            }
            Op::SyncJoined => {
                expects(2)?;
                let letter = r.anything()?;
                r.end()?;
                let (replica, digits) = sync.joining.take().ok_or(Code::NotFound)?.finish(letter)?;
                sync.joined = Some(replica);
                return reply(1, 16, |w| _ = w.text(&digits));
            }
            Op::SyncConfirm => {
                expects(1)?;
                r.end()?;
                let replica = sync.joined.take().ok_or(Code::NotFound)?;
                sync.link = Some(Box::new(Link::join(&folder, vault, session, replica)?));
                return done();
            }
            _ => {}
        }
        let link = sync.link.as_mut().ok_or(Code::NotFound)?;
        let list = |link: &Link| -> Outcome<Vec<_>> { Ok(link.replica().members()?.map(|(_, m)| (m.keys.clone(), m.role)).collect()) };
        match op {
            Op::SyncRequest => {
                expects(1)?;
                r.end()?;
                let q = sync.asked.insert(link.request()?);
                let room = q.send.as_ref().map_or(0, |p| p.body.len() + p.access.as_ref().map_or(0, String::len));
                if room > MESSAGE_MAX - 1024 {
                    return Err(Code::ResourceLimit);
                }
                reply(4, room + 256, |w| {
                    w.text(&q.group).u64(q.at).text(&q.pass).array(q.send.iter().len());
                    if let Some(p) = &q.send {
                        w.array(2).array(p.access.iter().len());
                        if let Some(a) = &p.access {
                            w.text(a);
                        }
                        w.bytes(&p.body);
                    }
                })
            }
            Op::SyncAnswered => {
                expects(3)?;
                let (status, body) = (u16::try_from(r.u64()?).map_err(|_| Code::BadRequest)?, r.anything()?);
                r.end()?;
                let asked = sync.asked.take().ok_or(Code::NotFound)?;
                let outcome = link.answered(vault, session, &asked, status, body)?;
                reply(1, 8, |w| _ = w.u64(outcome_number(outcome)))
            }
            Op::SyncStep => {
                expects(1)?;
                r.end()?;
                if !link.replica().joined() {
                    return Err(Code::SyncNotAllowed);
                }
                let p = link.step(vault, session, &OsEntropy)?;
                let room = (p.conflicts.len() + p.unreadable.len() + p.unusable.len()) * 18 + 64;
                reply(5, room, |w| {
                    w.u64(p.brought as u64);
                    items(w, &p.conflicts);
                    items(w, &p.unreadable);
                    items(w, &p.unusable);
                    w.u64(p.sending.into());
                })
            }
            Op::SyncInvite => {
                expects(1)?;
                r.end()?;
                sync.applicant = None;
                let invitation = sync.invitation.insert(link.replica().invite(&OsEntropy)?);
                let (code, places) = (invitation.code(), invitation.places());
                reply(3, code.len() + 128, |w| _ = w.bytes(&code).text(&places.request).text(&places.reply))
            }
            Op::SyncApplicant => {
                expects(2)?;
                let letter = r.anything()?;
                r.end()?;
                let (applicant, answer) = sync.invitation.take().ok_or(Code::NotFound)?.answer(&OsEntropy, letter)?;
                let applicant = sync.applicant.insert(applicant);
                reply(2, answer.len() + 32, |w| _ = w.text(&applicant.digits).bytes(&answer))
            }
            Op::SyncAdmit => {
                expects(2)?;
                let role = match r.u64()? {
                    1 => Role::Read,
                    2 => Role::Write,
                    3 => Role::Manage,
                    _ => return Err(Code::BadRequest),
                };
                r.end()?;
                let applicant = sync.applicant.as_ref().ok_or(Code::NotFound)?;
                let mut members = list(link)?;
                members.push((applicant.keys.clone(), role));
                link.change(vault, session, &OsEntropy, members, History::All)?;
                sync.applicant = None; // kept until then, as something else may have to be sent first
                done()
            }
            Op::SyncRemove => {
                expects(2)?;
                let device = r.digest()?;
                r.end()?;
                let mut members = list(link)?;
                let before = members.len();
                members.retain(|(keys, _)| keys.id() != device);
                if members.len() == before {
                    return Err(Code::NotFound);
                }
                link.change(vault, session, &OsEntropy, members, History::All)?;
                done()
            }
            Op::SyncChoices => {
                expects(2)?;
                let item = ItemId(r.id()?);
                r.end()?;
                let choices = link.choices(item)?;
                let mine = match vault.read(session, item) {
                    Ok((_, p)) => Some(p),
                    Err(VaultError::NotFound) => None,
                    Err(e) => return Err(e.into()),
                };
                let mut found = Vec::new();
                for c in &choices {
                    let (state, [title, username, site], other) = match &c.content {
                        Ok(Some(p)) => (1, names(p, 160), mine.as_ref().map_or(Ok(512), |m| differences(m, p))?),
                        Ok(None) => (0, [""; 3], 0),
                        Err(_) => (2, [""; 3], 0),
                    };
                    found.push((c, state, [title, username, site], other));
                }
                if found.len() > VERSIONS {
                    return Err(Code::ResourceLimit);
                }
                reply(found.len(), found.len() * 640, |w| {
                    for (c, state, [title, username, site], other) in &found {
                        w.array(7).array(2).bytes(&c.id.commit.0).u64(c.id.index).bytes(&c.author.0).u64(*state);
                        w.text(title).text(username).text(site).u64(*other);
                    }
                })
            }
            Op::SyncChoose => {
                expects(4)?;
                let item = ItemId(r.id()?);
                let version = |r: &mut Request<'_>| {
                    r.tuple(2)?;
                    Ok(VersionId { commit: r.digest()?, index: r.u64()? })
                };
                let seen = (0..r.array(VERSIONS)?).map(|_| version(&mut r)).collect::<Outcome<Vec<_>>>()?;
                let wanted = r.some(version)?;
                r.end()?;
                link.choose(vault, session, &OsEntropy, item, &seen, wanted)?;
                done()
            }
            Op::SyncSettle => {
                expects(1)?;
                r.end()?;
                link.settle(vault, session)?;
                done()
            }
            _ => Err(Code::BadRequest),
        }
    }
}
