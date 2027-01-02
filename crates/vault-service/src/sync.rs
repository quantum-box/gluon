//! The operations for sync. The network, the camera and the questions to the owner are the caller's.

use super::*;
use zeroize::Zeroize;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use vault_crypto::SecretKey;
use vault_link::{Answering, Entering, Greeting, Link, Met, Opened, Sharing, SpareState, Spares, Web};
use vault_sync::{Applicant, History, Invitation, Joining, Outcome as Answer, Replica, Role, Room, SyncError, VersionId};

/// Everything between two operations. Nothing of it outlives a lock, except what the link has on disk.
#[derive(Default)]
pub(crate) struct Syncing {
    link: Option<Box<Link>>,
    /// With the group of an item or a person, or none for the own devices.
    asked: Option<(Option<Digest>, vault_sync::Request)>,
    /// Whom to ask in this round, the own devices first.
    round: VecDeque<Option<Digest>>,
    /// Those that got no further in this round. Asking again at once would not help.
    stuck: BTreeSet<Digest>,
    sharing: Option<Sharing>,
    greeting: Option<Greeting>,
    answering: Option<Answering>,
    met: Option<Met>,
    invitation: Option<Invitation>,
    applicant: Option<Applicant>,
    joining: Option<Joining>,
    joined: Option<Replica>,
    spares: Option<Spares>,
    entering: Option<Entering>,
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
        Role::Spare => 0,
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

/// The first time that the server is full, the next step may let it drop what nobody needs.
fn once_more(o: Answer, was_full: bool) -> Answer {
    if o == Answer::Full && !was_full { Answer::More } else { o }
}

fn percent(r: Room) -> u64 {
    (u128::from(r.used) * 100 / u128::from(r.max.max(1))).min(100) as u64
}

/// Go on, without anything having arrived.
const NEXT: u64 = 6;

impl Syncing {
    /// What belongs to other people, once the own devices are known.
    fn people(&mut self, folder: &Path, vault: &Vault<Store, Checkpoints>, session: &Session) -> Outcome<Option<(&mut Link, &mut Sharing)>> {
        let Some(link) = self.link.as_mut().filter(|l| l.replica().joined()) else { return Ok(None) };
        if self.sharing.is_none() {
            let mut sharing = Sharing::new(folder);
            sharing.load(link, vault, session)?;
            self.sharing = Some(sharing);
        }
        Ok(self.sharing.as_mut().map(|s| (&mut **link, s)))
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
    // When it was changed differs wherever anything does, and so does what was there before.
    let kept = |p: &ItemPayload| {
        let mut s = p.shelf.clone();
        (s.created, s.changed) = (0, 0);
        s.replaced.clear();
        s
    };
    let shelf = if kept(a) == kept(b) { 0 } else { 1024 };
    let only = |p: &ItemPayload, part: usize| {
        let mut p = ItemPayload::decode(p.schema(), &p.encode()?)?;
        (p.kind, p.rules, p.shelf) = (ItemKind::Note, vec![], Default::default());
        clear.iter().enumerate().filter(|(i, _)| *i != part).for_each(|(_, clear)| clear(&mut p));
        p.encode()
    };
    let mut found = shelf + if a.kind == b.kind { 0 } else { 256 };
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
        let shared = place_folder(&self.root, place).join("share");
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
            Sharing::leave(&shared)?;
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
                let members: Vec<_> = replica.members()?.filter(|(_, m)| m.role != Role::Spare).collect();
                return reply(3, members.len() * 40, |w| {
                    w.u64(1).array(members.len());
                    for (id, m) in &members {
                        w.array(4).bytes(&id.0).u64(role_number(m.role)).u64((**id == me).into()).u64(replica.came_alone(id).into());
                    }
                    w.u64(replica.conflicting().into());
                });
            }
            Op::SyncFound => {
                expects(1)?;
                r.end()?;
                Sharing::leave(&shared)?; // from before, and of no use any more
                sync.spares = None;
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
                Sharing::leave(&shared)?;
                sync.spares = None;
                sync.link = Some(Box::new(Link::join(&folder, vault, session, replica)?));
                return done();
            }
            _ => {}
        }
        if (Op::SpareState as u32..=Op::SpareAnswered as u32).contains(&(op as u32)) {
            return spare(op, count, r, sync, &folder, &shared, vault, session);
        }
        if op as u32 >= Op::ShareState as u32 {
            return share(op, count, r, sync, &shared, vault, session);
        }
        if op == Op::SyncRequest && sync.round.is_empty() {
            // What is with other people must not keep the own devices apart.
            let others: Vec<_> = sync.people(&shared, vault, session).ok().flatten().map_or(vec![], |(_, s)| s.links().map(|(g, _)| Some(g)).collect());
            sync.round = [None].into_iter().chain(others).collect();
            sync.stuck.clear();
        }
        if matches!(op, Op::SyncChoices | Op::SyncChoose) {
            sync.people(&shared, vault, session)?;
        }
        let link = sync.link.as_mut().ok_or(Code::NotFound)?;
        let list = |link: &Link| -> Outcome<Vec<_>> { Ok(link.replica().members()?.map(|(_, m)| (m.keys.clone(), m.role)).collect()) };
        match op {
            Op::SyncRequest => {
                expects(1)?;
                r.end()?;
                let mut q = None;
                while let (None, Some(whom)) = (&q, sync.round.front()) {
                    let one = match (whom, &mut sync.sharing) {
                        (Some(g), Some(s)) => s.links().find(|(l, _)| l == g).and_then(|(_, l)| l.request().ok()),
                        (Some(_), None) => None,
                        (None, _) => Some(link.request()?),
                    };
                    match one {
                        Some(one) => q = Some((*whom, one)),
                        None => _ = sync.round.pop_front(),
                    }
                }
                // The last ones may be gone, and then the own devices are asked once more.
                let q = match q {
                    Some(q) => q,
                    None => (None, link.request()?),
                };
                let q = &sync.asked.insert(q).1;
                let room = q.send.as_ref().map_or(0, |p| p.body.len() + p.access.as_ref().map_or(0, String::len));
                if room > MESSAGE_MAX - 1024 {
                    return Err(Code::ResourceLimit);
                }
                reply(5, room + 256, |w| {
                    w.text(&q.group).u64(q.at).text(&q.more).text(&q.pass).array(q.send.iter().len());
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
                let (whom, asked) = sync.asked.take().ok_or(Code::NotFound)?;
                let outcome = match whom {
                    None => {
                        let before = link.full();
                        let done = link.answered(vault, session, &asked, status, body).map(|o| once_more(o, before));
                        if !matches!(done, Ok(Answer::More | Answer::Quiet)) {
                            sync.round.clear();
                        }
                        done?
                    }
                    Some(g) => {
                        let theirs = sync.sharing.as_mut().and_then(|s| s.links().find(|(l, _)| *l == g)).ok_or(Code::NotFound)?.1;
                        let before = theirs.full();
                        match theirs.answered(vault, session, &asked, status, body).map(|o| once_more(o, before)) {
                            Ok(o @ (Answer::More | Answer::Quiet)) => o,
                            // Not now, not let in yet, or no longer, or wrong. The others and the own devices go
                            // on, and this one is asked again the next time.
                            _ => {
                                sync.stuck.insert(g);
                                Answer::Quiet
                            }
                        }
                    }
                };
                if outcome == Answer::Quiet {
                    sync.round.pop_front();
                }
                let more = outcome == Answer::Quiet && !sync.round.is_empty();
                reply(1, 8, |w| _ = w.u64(if more { NEXT } else { outcome_number(outcome) }))
            }
            Op::SyncStep => {
                expects(1)?;
                r.end()?;
                if !link.replica().joined() {
                    return Err(Code::SyncNotAllowed);
                }
                let mut p = link.step(vault, session, &OsEntropy)?;
                let own = link.room();
                // A trouble with someone else is told, and does not stop the own devices.
                let told = sync.people(&shared, vault, session).and_then(|both| match both {
                    Some((own, sharing)) => Ok(sharing.tend(own, vault, session, &OsEntropy)?),
                    None => Ok(vault_link::Tended::default()),
                });
                let (told, trouble) = match told {
                    Ok(t) => (t, 0),
                    Err(e) => (vault_link::Tended::default(), e as u64),
                };
                p.brought += told.brought;
                p.conflicts.extend(told.conflicts);
                p.unusable.extend(told.unusable);
                p.sending |= told.sending.iter().any(|g| !sync.stuck.contains(g));
                let room = (p.conflicts.len() + p.unreadable.len() + p.unusable.len() + told.kept.len()) * 18 + 64;
                let others = sync.sharing.as_mut().into_iter().flat_map(|s| s.links()).filter_map(|(_, l)| l.room());
                let used = own.into_iter().chain(others).map(percent).max().unwrap_or(0);
                reply(8, room, |w| {
                    w.u64(p.brought as u64);
                    items(w, &p.conflicts);
                    items(w, &p.unreadable);
                    items(w, &p.unusable);
                    items(w, &told.kept);
                    w.u64(trouble).u64(p.sending.into()).u64(used);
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
                let members = link.without(&device)?.ok_or(Code::NotFound)?;
                link.change(vault, session, &OsEntropy, members, History::All)?;
                done()
            }
            Op::SyncChoices => {
                expects(2)?;
                let item = ItemId(r.id()?);
                r.end()?;
                let mut choices = link.choices(item)?;
                let others = with_someone(&choices, sync.sharing.as_ref(), vault, session, item);
                // Others never see how it is kept here, and choosing a version of theirs changes nothing of it.
                let ignored = if others.is_some() { 1024 } else { 0 };
                if let Some(others) = others {
                    choices = others;
                }
                let mine = match vault.read(session, item) {
                    Ok((_, p)) => Some(p),
                    Err(VaultError::NotFound) => None,
                    Err(e) => return Err(e.into()),
                };
                let mut found = Vec::new();
                for c in &choices {
                    let (state, [title, username, site], other) = match &c.content {
                        Ok(Some(p)) => (1, names(p, 160), mine.as_ref().map_or(Ok(512), |m| differences(m, p))? & !ignored),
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
                match sync.sharing.as_mut() {
                    Some(s) if with_someone(&link.choices(item)?, Some(s), vault, session, item).is_some() => s.choose(vault, session, &OsEntropy, item, &seen, wanted)?,
                    _ => link.choose(vault, session, &OsEntropy, item, &seen, wanted)?,
                }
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

/// The versions between two people, if the own devices agree on the item.
fn with_someone(own: &[vault_link::Choice], sharing: Option<&Sharing>, vault: &Vault<Store, Checkpoints>, session: &Session, item: ItemId) -> Option<Vec<vault_link::Choice>> {
    sharing.filter(|_| own.len() < 2)?.choices(vault, session, item).ok().filter(|c| c.len() > 1)
}

/// The operations for the Secret Key (docs/adr/0012-start-anywhere.md).
#[allow(clippy::too_many_arguments)]
fn spare(op: Op, count: usize, mut r: Request<'_>, sync: &mut Syncing, folder: &Path, shared: &Path, vault: &mut Vault<Store, Checkpoints>, session: &Session) -> Outcome<Reply> {
    let expects = |n: usize| if count == n { Ok(()) } else { Err(Code::BadRequest) };
    let done = || reply(0, 8, |_| ());
    let ask = |web: Option<Web>, sending: bool| {
        reply(2, web.as_ref().map_or(0, |w| w.body.len() + w.header.as_ref().map_or(0, |h| h.1.len())) + 512, |w| {
            w.array(web.iter().len());
            if let Some(q) = &web {
                w.array(5).text(q.method).text(&q.path).text(&q.pass).array(q.header.iter().len());
                if let Some((name, value)) = &q.header {
                    w.array(2).text(name).text(value);
                }
                w.bytes(&q.body);
            }
            w.u64(sending.into());
        })
    };
    if sync.spares.is_none() && sync.link.is_some() {
        sync.spares = Some(Spares::open(folder, vault, session)?);
    }
    match op {
        Op::SpareNew => {
            expects(1)?;
            r.end()?;
            let code = SecretKey::generate(&OsEntropy)?.to_code();
            return reply(1, 128, |w| _ = w.text(&code));
        }
        Op::SpareEnter => {
            expects(4)?;
            let (code, password) = (SecretKey::from_code(r.text(limits::SHORT_FIELD)?)?, r.text(limits::PASSWORD)?);
            let role = match r.u64()? {
                2 => Role::Write,
                3 => Role::Manage,
                _ => return Err(Code::BadRequest),
            };
            r.end()?;
            if sync.link.as_ref().is_some_and(|l| l.replica().joined()) {
                return Err(Code::AlreadyExists);
            }
            (sync.link, sync.spares) = (None, None);
            sync.entering = Some(Entering::new(folder, role, code, password.as_bytes())?);
            return done();
        }
        Op::SpareRequest if sync.entering.is_some() => {
            expects(1)?;
            r.end()?;
            return ask(sync.entering.as_mut().map(Entering::request).transpose()?, false);
        }
        Op::SpareAnswered if sync.entering.is_some() => {
            expects(3)?;
            let (status, body) = (u16::try_from(r.u64()?).map_err(|_| Code::BadRequest)?, r.anything()?);
            r.end()?;
            let mut entering = sync.entering.take().ok_or(Code::NotFound)?;
            let outcome = entering.answered(vault, session, &OsEntropy, status, body)?;
            match outcome {
                Answer::More | Answer::Later => sync.entering = Some(entering),
                Answer::Quiet => {
                    Sharing::leave(shared)?;
                    entering.finish(vault, session)?;
                    // Read again from the disk: it may have come further while this was going on.
                    (sync.link, sync.spares, sync.sharing) = (None, None, None);
                }
                _ => {}
            }
            return reply(1, 8, |w| _ = w.u64(outcome_number(outcome)));
        }
        _ => {}
    }
    let (Some(link), Some(spares)) = (&mut sync.link, &mut sync.spares) else {
        return if op == Op::SpareState && count == 1 && r.end().is_ok() { reply(1, 8, |w| _ = w.u64(0)) } else { Err(Code::NotFound) };
    };
    match op {
        Op::SpareState => {
            expects(1)?;
            r.end()?;
            let state = match spares.state(link)? {
                SpareState::None => 0,
                SpareState::Waiting => 1,
                SpareState::Ready => 2,
                SpareState::Elsewhere => 3,
            };
            reply(1, 8, |w| _ = w.u64(state))
        }
        Op::SpareMake => {
            expects(3)?;
            let (code, password) = (SecretKey::from_code(r.text(limits::SHORT_FIELD)?)?, r.text(limits::PASSWORD)?.as_bytes());
            r.end()?;
            if !vault.is_password(session, password)? {
                return Err(Code::UnlockFailed);
            }
            spares.make(link, vault, session, &OsEntropy, code, password)?;
            done()
        }
        Op::SpareShow => {
            expects(1)?;
            r.end()?;
            let code = spares.secret(link)?.ok_or(Code::NotFound)?.to_code();
            reply(1, 128, |w| _ = w.text(&code))
        }
        Op::SpareRequest => {
            expects(1)?;
            r.end()?;
            let web = spares.tend(link, vault, session, &OsEntropy)?;
            let sending = link.request()?.send.is_some();
            ask(web, sending)
        }
        Op::SpareAnswered => {
            expects(3)?;
            let status = u16::try_from(r.u64()?).map_err(|_| Code::BadRequest)?;
            r.anything()?;
            r.end()?;
            let outcome = spares.answered(vault, session, status)?;
            reply(1, 8, |w| _ = w.u64(outcome_number(outcome)))
        }
        _ => Err(Code::BadRequest),
    }
}

fn given_role(n: u64) -> Outcome<Option<(Role, bool)>> {
    match n {
        0 => Ok(None),
        1 | 5 => Ok(Some((Role::Read, n > 4))),
        2 | 6 => Ok(Some((Role::Write, n > 4))),
        _ => Err(Code::BadRequest),
    }
}
fn told_role(role: Option<Role>, programs: bool) -> u64 {
    role.map_or(0, |r| role_number(r) + if programs { 4 } else { 0 })
}

/// What this device may do with the vaults of other people.
#[derive(Default)]
pub(crate) struct Theirs {
    /// Those that are still shared, and whether the owner here may write.
    vaults: BTreeMap<String, bool>,
    /// Items that came one by one.
    single: BTreeSet<ItemId>,
}

impl Theirs {
    /// Whether an item in this vault may be changed. What is no longer shared is a copy, and nobody else's business.
    pub(crate) fn may_change(all: &Outcome<Self>, place: &str) -> Outcome<()> {
        if !vault_link::is_foreign(place) {
            return Ok(());
        }
        let all = all.as_ref().map_err(|e| *e)?;
        if all.vaults.get(place).is_none_or(|writes| *writes) { Ok(()) } else { Err(Code::SyncNotAllowed) }
    }
    /// From one vault to another.
    pub(crate) fn may_move(all: &Outcome<Self>, item: Option<ItemId>, from: &str, to: &str) -> Outcome<()> {
        if from == to || !vault_link::is_foreign(from) && !vault_link::is_foreign(to) {
            return Ok(());
        }
        let all = all.as_ref().map_err(|e| *e)?;
        let may = all.vaults.get(to) == Some(&true) && item.is_none_or(|i| !all.single.contains(&i));
        if may && !vault_link::is_foreign(from) { Ok(()) } else { Err(Code::SyncNotAllowed) }
    }
    /// Whether the whole vault may go: only once its owner has ended it.
    pub(crate) fn may_drop(all: &Outcome<Self>, place: &str) -> Outcome<()> {
        if !vault_link::is_foreign(place) {
            return Ok(());
        }
        if all.as_ref().map_err(|e| *e)?.vaults.contains_key(place) { Err(Code::SyncNotAllowed) } else { Ok(()) }
    }
}

/// The operations for sharing with other people (docs/adr/0009-sharing.md).
fn share(op: Op, count: usize, mut r: Request<'_>, sync: &mut Syncing, folder: &Path, vault: &mut Vault<Store, Checkpoints>, session: &Session) -> Outcome<Reply> {
    let expects = |n: usize| if count == n { Ok(()) } else { Err(Code::BadRequest) };
    let done = || reply(0, 8, |_| ());
    if op == Op::ShareAnswered {
        expects(2)?;
        let letter = r.anything()?;
        r.end()?;
        let met = sync.answering.take().ok_or(Code::NotFound)?.finish(letter)?;
        let met = sync.met.insert(met);
        return reply(1, 16, |w| _ = w.text(&met.digits));
    }
    if op == Op::ShareGreeted {
        expects(2)?;
        let letter = r.anything()?;
        r.end()?;
        let (met, answer) = sync.greeting.take().ok_or(Code::NotFound)?.answer(&OsEntropy, letter)?;
        let met = sync.met.insert(met);
        return reply(2, answer.len() + 32, |w| _ = w.text(&met.digits).bytes(&answer));
    }
    if op == Op::ShareKeep {
        expects(2)?;
        let name = r.text(limits::SHORT_FIELD)?;
        r.end()?;
        let met = sync.met.take().ok_or(Code::NotFound)?;
        let (own, sharing) = sync.people(folder, vault, session)?.ok_or(Code::SyncNotAllowed)?;
        sharing.keep(own, vault, session, met, name)?;
        return done();
    }
    let (own, sharing) = sync.people(folder, vault, session)?.ok_or(Code::SyncNotAllowed)?;
    match op {
        Op::ShareState => {
            expects(1)?;
            r.end()?;
            let (contacts, shared, received, barred) = (sharing.contacts(own)?, sharing.shared(own)?, sharing.received(own)?, all_barred(own, sharing, vault, session)?);
            let room = contacts.iter().map(|c| c.name.len() + 64).sum::<usize>() + (shared.len() + received.len() + barred.len()) * 96 + 64;
            reply(4, room, |w| {
                w.array(contacts.len());
                for c in &contacts {
                    w.array(3).bytes(&c.group.0).text(&c.name).u64(sharing.devices(own, c.group) as u64);
                }
                for all in [
                    shared.iter().map(|s| (s.item, s.contact, s.role, s.programs)).collect::<Vec<_>>(),
                    received.iter().map(|s| (s.item, s.contact, s.role, s.programs)).collect(),
                ] {
                    w.array(all.len());
                    for (item, contact, role, programs) in all {
                        w.array(3).bytes(&item.0).bytes(&contact.0).u64(told_role(role, programs));
                    }
                }
                w.array(barred.len());
                for item in &barred {
                    w.bytes(&item.0);
                }
            })
        }
        Op::ShareGreet => {
            expects(1)?;
            r.end()?;
            let new = sharing.greet(own, vault, session, &OsEntropy)?;
            (sync.met, sync.answering) = (None, None);
            let new = sync.greeting.insert(new);
            let (code, places) = (new.code(), new.places());
            reply(3, code.len() + 128, |w| _ = w.bytes(&code).text(&places.request).text(&places.reply))
        }
        Op::ShareAnswer => {
            expects(2)?;
            let code = r.anything()?;
            r.end()?;
            let (new, letter) = sharing.answer(own, &OsEntropy, code)?;
            (sync.met, sync.greeting) = (None, None);
            let places = sync.answering.insert(new).places();
            reply(3, letter.len() + 128, |w| _ = w.bytes(&letter).text(&places.request).text(&places.reply))
        }
        Op::ShareItem => {
            expects(4)?;
            let (item, contact, role) = (ItemId(r.id()?), r.digest()?, r.u64()?);
            r.end()?;
            let role = given_role(role)?;
            if role.is_some() && vault.read(session, item)?.1.shelf.trashed.is_some() {
                return Err(Code::NotFound);
            }
            match role {
                Some((role, programs)) => _ = sharing.share(own, vault, session, &OsEntropy, item, contact, role, programs)?,
                None => {
                    let these: Vec<_> = sharing.shared(own)?.into_iter().filter(|s| (s.item, s.contact) == (item, contact)).collect();
                    if these.is_empty() {
                        return Err(Code::NotFound);
                    }
                    for s in these {
                        sharing.take_back(own, s.group, contact)?;
                    }
                }
            }
            done()
        }
        Op::ShareVaults => {
            expects(1)?;
            r.end()?;
            let (given, got) = sharing.vaults(own)?;
            reply(2, (given.len() + got.len()) * (limits::SHORT_FIELD + 64) + 16, |w| {
                for all in [&given, &got] {
                    w.array(all.len());
                    for v in all {
                        w.array(3).text(&v.place).bytes(&v.contact.0).u64(told_role(v.role, v.programs));
                    }
                }
            })
        }
        Op::ShareVault => {
            expects(4)?;
            let (place, contact, role) = (r.text(limits::SHORT_FIELD)?, r.digest()?, r.u64()?);
            r.end()?;
            match given_role(role)? {
                Some((role, programs)) => {
                    vaults::ensure_named(vault, session, place)?;
                    sharing.share_vault(own, vault, session, &OsEntropy, place, contact, role, programs)?;
                }
                None => {
                    let these: Vec<_> = sharing.vaults(own)?.0.into_iter().filter(|s| (&*s.place, s.contact) == (place, contact)).collect();
                    if these.is_empty() {
                        return Err(Code::NotFound);
                    }
                    for s in these {
                        sharing.take_back(own, s.group, contact)?;
                    }
                }
            }
            done()
        }
        Op::ShareFollow => {
            expects(2)?;
            let item = ItemId(r.id()?);
            r.end()?;
            sharing.follow(vault, session, item)?;
            done()
        }
        Op::ShareForget => {
            expects(2)?;
            let contact = r.digest()?;
            r.end()?;
            sharing.forget(own, contact)?;
            done()
        }
        _ => Err(Code::BadRequest),
    }
}

/// Each item that came from someone else, one by one or in a vault, unless they let programs here use it.
fn all_barred(own: &Link, sharing: &Sharing, vault: &Vault<Store, Checkpoints>, s: &Session) -> Outcome<Vec<ItemId>> {
    let open = sharing.vaults(own)?.1.into_iter().filter(|v| v.programs && v.role.is_some()).map(|v| v.place).collect();
    let mut all = in_closed_vaults(vault, s, &open)?;
    all.extend(sharing.barred(own)?);
    Ok(all)
}
/// What is no longer shared says itself that it came from someone else.
fn in_closed_vaults(vault: &Vault<Store, Checkpoints>, s: &Session, open: &BTreeSet<String>) -> Outcome<Vec<ItemId>> {
    let mut all = vec![];
    each_stored(vault, s, |id, _, p| {
        if vault_link::is_foreign(&p.shelf.place) && !open.contains(&p.shelf.place) {
            all.push(id);
        }
    })?;
    Ok(all)
}

impl Slot {
    /// Where the vault is. What is kept for sync is read from there, if it was not yet.
    fn place(&mut self) -> Outcome<PathBuf> {
        let place = self.registry.current()?.ok_or(Code::NotFound)?;
        let place = place_folder(&self.root, place);
        let (_, session) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        let vault = self.vault.as_ref().ok_or(Code::NotFound)?;
        if self.sync.link.is_none()
            && let Opened::Link(link) = Link::open(&place.join("sync"), vault, session)?
        {
            self.sync.link = Some(link);
        }
        Ok(place)
    }

    /// What other people share, and do not let programs use. An error if it cannot be told.
    pub(crate) fn barred(&mut self) -> Outcome<Vec<ItemId>> {
        let place = self.place()?;
        let (_, session) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        let vault = self.vault.as_ref().ok_or(Code::NotFound)?;
        match self.sync.people(&place.join("share"), vault, session)? {
            Some((own, sharing)) => all_barred(own, sharing, vault, session),
            None => in_closed_vaults(vault, session, &BTreeSet::new()),
        }
    }

    pub(crate) fn theirs(&mut self) -> Outcome<Theirs> {
        let place = self.place()?;
        let (_, session) = self.session.as_ref().ok_or(Code::SessionExpired)?;
        let vault = self.vault.as_ref().ok_or(Code::NotFound)?;
        let Some((own, sharing)) = self.sync.people(&place.join("share"), vault, session)? else { return Ok(Theirs::default()) };
        let vaults = sharing.vaults(own)?.1.into_iter().map(|v| (v.place, v.role >= Some(Role::Write)));
        Ok(Theirs { vaults: vaults.collect(), single: sharing.foreign(own)? })
    }
}
