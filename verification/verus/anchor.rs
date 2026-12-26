//! Unbounded proofs about falling behind: any number of states, any number of events.
//!
//! Part 1 proves the shipped decisions themselves. The bodies are the text of
//! `rules::require_successor` and `rules::standing`; `run.sh` fails if either differs
//! (lines ending in `//@` are proof only).
//! Part 2 proves what they achieve over time, on a model of saving, replacing all keys and swapping.

use vstd::prelude::*;

verus! {

#[derive(Clone, Copy, PartialEq, Eq, Structural)]
pub struct D(pub u64);

pub enum VaultError { RollbackRejected, Other }

type Result<T> = core::result::Result<T, VaultError>;

pub const MAX_CATCH_UP: usize = 4;

/// `known` is reached from `head` by following at most `n` authenticated parent links.
pub open spec fn descends<T>(parent: Map<T, T>, n: nat, head: T, known: T) -> bool
    decreases n
{
    head == known || (n > 0 && parent.dom().contains(head) && descends(parent, (n - 1) as nat, parent[head], known))
}

// ---------------------------------------------------------------- Part 1: the decision

pub fn require_successor<F: Fn(D) -> Result<Option<D>>>(head: D, known: D, parent: F, Ghost(links): Ghost<Map<D, D>>) -> (r: Result<()>)
    requires
        forall|d: D| call_requires(parent, (d,)),
        // What authentication gives us: a link or its absence is only ever reported truthfully.
        forall|d: D, p: D| call_ensures(parent, (d,), Ok(Some(p))) ==> links.contains_pair(d, p),
        forall|d: D| call_ensures(parent, (d,), Ok(None::<D>)) ==> !links.dom().contains(d),
    ensures
        r is Ok ==> descends(links, MAX_CATCH_UP as nat, head, known),
{
// BODY require_successor
    let mut at = head;
    for _i in 0..MAX_CATCH_UP + 1
        invariant_except_break //@
            forall|d: D| call_requires(parent, (d,)), //@
            forall|d: D, p: D| call_ensures(parent, (d,), Ok(Some(p))) ==> links.contains_pair(d, p), //@
            _i <= MAX_CATCH_UP ==> (descends(links, (MAX_CATCH_UP - _i) as nat, at, known) ==> descends(links, MAX_CATCH_UP as nat, head, known)), //@
    {
        if at == known {
            return Ok(());
        }
        let ghost before = at; //@
        match parent(at)? {
            Some(p) => at = p,
            None => break,
        }
        assert(links.contains_pair(before, at)); //@
    }
    Err(VaultError::RollbackRejected)
// END
}

/// A vault's identity and one of its states.
#[derive(Clone, Copy, PartialEq, Eq, Structural)]
pub struct V(pub u64, pub D);

pub enum Standing { Current, Interrupted, Replacement }

pub fn standing<F: FnOnce() -> Result<()>>(known: V, next: Option<V>, found: V, follows: F) -> (r: Result<Standing>)
    requires
        call_requires(follows, ()),
    ensures
        r matches Ok(Standing::Replacement) ==> next == Some(found),
        r matches Ok(Standing::Interrupted) ==> next is Some && found == known,
        r matches Ok(Standing::Current) ==> next is None && call_ensures(follows, (), Ok(())),
        next is Some && (next == Some(found) || found == known) ==> r is Ok,
{
// BODY standing
    match next {
        Some(n) if found == n => Ok(Standing::Replacement),
        Some(_) if found == known => Ok(Standing::Interrupted),
        Some(_) => Err(VaultError::RollbackRejected),
        None => {
            follows()?;
            Ok(Standing::Current)
        }
    }
// END
}

// ---------------------------------------------------------------- Part 2: over time

pub struct World {
    /// Every state ever built, and the state whose contents it continues.
    pub parent: Map<nat, nat>,
    /// States that begin a new vault with new keys. They carry no link to what they replaced.
    pub fresh: Set<nat>,
    /// States are numbered in order of creation; `next` is unused so far.
    pub next: nat,
    /// What the database file currently holds.
    pub disk: nat,
    /// The checkpoint kept outside the database: the last accepted state,
    pub note: nat,
    /// and the one state announced to replace it.
    pub announced: Option<nat>,
}

pub open spec fn sane(w: World) -> bool {
    &&& w.disk < w.next
    &&& w.note < w.next
    &&& forall|s: nat| #[trigger] w.parent.dom().contains(s) ==> s < w.next && w.parent[s] < s
    &&& (w.announced matches Some(n) ==> w.parent.dom().contains(n) && w.parent[n] == w.note)
}

/// The links an unlock can actually check: a new vault has none to the one before.
pub open spec fn links(w: World) -> Map<nat, nat> { w.parent.remove_keys(w.fresh) }

pub open spec fn accepted(w: World) -> bool {
    match w.announced {
        Some(n) => w.disk == n || w.disk == w.note,
        None => descends(links(w), MAX_CATCH_UP as nat, w.disk, w.note),
    }
}

/// A write is allowed only once the checkpoint has caught up and no replacement is announced.
/// A crash or a failed checkpoint leaves the new state committed and the note behind.
pub open spec fn write(a: World, b: World) -> bool {
    &&& a.disk == a.note && a.announced is None
    &&& b.parent == a.parent.insert(a.next, a.disk)
    &&& b.fresh == a.fresh && !a.fresh.contains(a.next)
    &&& b.next == a.next + 1
    &&& b.disk == a.next
    &&& b.announced is None
    &&& (b.note == a.note || b.note == b.disk)
}

/// Builds a new vault beside the current one and announces it. Saving the announcement may fail,
/// and an earlier announcement is overwritten.
pub open spec fn announce(a: World, b: World) -> bool {
    &&& a.disk == a.note
    &&& b.parent == a.parent.insert(a.next, a.disk)
    &&& b.fresh == a.fresh.insert(a.next)
    &&& b.next == a.next + 1
    &&& b.disk == a.disk && b.note == a.note
    &&& (b.announced == a.announced || b.announced == Some(a.next))
}

/// Puts the announced vault in place.
pub open spec fn swap(a: World, b: World) -> bool {
    &&& a.announced is Some && a.disk == a.note
    &&& b == (World { disk: a.announced->0, ..a })
}

/// Unlocking moves the note only after acceptance, and may fail to move it.
/// The old vault, found while a replacement is announced, moves nothing.
pub open spec fn unlock(a: World, b: World) -> bool {
    ||| a == b
    ||| accepted(a) && a.announced is None && b == (World { note: a.disk, ..a })
    ||| a.announced == Some(a.disk) && b == (World { note: a.disk, announced: None, ..a })
}

/// The owner decides to stay with the old vault.
pub open spec fn cancel(a: World, b: World) -> bool {
    a.announced is Some && a.disk == a.note && b == (World { announced: None, ..a })
}

/// The attacker puts back any state that was ever built, even one that never came into use.
pub open spec fn replace(a: World, b: World) -> bool {
    b.disk < a.next && b == (World { disk: b.disk, ..a })
}

pub open spec fn honest(a: World, b: World) -> bool {
    write(a, b) || announce(a, b) || swap(a, b) || unlock(a, b) || cancel(a, b)
}

pub open spec fn step(a: World, b: World) -> bool { honest(a, b) || replace(a, b) }

pub open spec fn follows(w: World, head: nat, known: nat) -> bool {
    exists|n: nat| descends(w.parent, n, head, known)
}

proof fn grows(p: Map<nat, nat>, q: Map<nat, nat>, n: nat, head: nat, known: nat)
    requires p.submap_of(q), descends(p, n, head, known),
    ensures descends(q, n, head, known),
    decreases n
{
    if head != known {
        assert(p.contains_key(head) && q.contains_key(head) && p[head] == q[head]);
        grows(p, q, (n - 1) as nat, p[head], known);
    }
}

proof fn joins(p: Map<nat, nat>, n: nat, m: nat, a: nat, b: nat, c: nat)
    requires descends(p, n, a, b), descends(p, m, b, c),
    ensures descends(p, n + m, a, c),
    decreases n
{
    if a != b { joins(p, (n - 1) as nat, m, p[a], b, c); }
    else { widens(p, m, n + m, a, c); }
}

proof fn widens(p: Map<nat, nat>, n: nat, m: nat, a: nat, b: nat)
    requires descends(p, n, a, b), n <= m,
    ensures descends(p, m, a, b),
    decreases n
{
    if a != b { widens(p, (n - 1) as nat, (m - 1) as nat, p[a], b); }
}

proof fn links_go_back(w: World, n: nat, head: nat, known: nat)
    requires sane(w), descends(w.parent, n, head, known),
    ensures known <= head,
    decreases n
{
    if head != known { links_go_back(w, (n - 1) as nat, w.parent[head], known); }
}

/// Whatever is accepted continues the last accepted state.
proof fn accepted_follows(w: World)
    requires sane(w), accepted(w),
    ensures follows(w, w.disk, w.note),
{
    assert(descends(w.parent, 0, w.note, w.note));
    match w.announced {
        Some(n) => {
            if w.disk == n && n != w.note {
                assert(descends(w.parent, 0, w.parent[n], w.note));
                assert(descends(w.parent, 1, n, w.note));
            }
        }
        None => {
            assert(links(w).submap_of(w.parent));
            grows(links(w), w.parent, MAX_CATCH_UP as nat, w.disk, w.note);
        }
    }
}

proof fn one_step(a: World, b: World)
    requires sane(a), step(a, b),
    ensures sane(b), a.parent.submap_of(b.parent), follows(b, b.note, a.note),
{
    assert(descends(b.parent, 0, a.note, a.note));
    if b.note != a.note {
        if write(a, b) {
            assert(b.parent[b.disk] == a.note);
            assert(descends(b.parent, 0, b.parent[b.note], a.note));
            assert(descends(b.parent, 1, b.note, a.note));
        } else {
            accepted_follows(a);
        }
    }
}

pub open spec fn history(t: Seq<World>) -> bool {
    &&& t.len() > 0
    &&& sane(t[0])
    &&& forall|i: int| 0 <= i < t.len() - 1 ==> step(#[trigger] t[i], t[i + 1])
}

/// However events are ordered and however many there are, the checkpoint only moves forward.
pub proof fn the_checkpoint_never_goes_back(t: Seq<World>, i: int, j: int)
    requires history(t), 0 <= i <= j < t.len(),
    ensures sane(t[j]), t[i].parent.submap_of(t[j].parent), follows(t[j], t[j].note, t[i].note),
    decreases j
{
    hide(step);
    hide(sane);
    if j == i {
        if i > 0 { the_checkpoint_never_goes_back(t, i - 1, i - 1); one_step(t[i - 1], t[i - 1 + 1]); }
        assert(descends(t[j].parent, 0, t[j].note, t[i].note));
    } else {
        the_checkpoint_never_goes_back(t, i, j - 1);
        assert(step(t[j - 1], t[j - 1 + 1]));
        one_step(t[j - 1], t[j]);
        let (old, new, start) = (t[j - 1], t[j], t[i].note);
        assert forall|k: nat| #[trigger] t[i].parent.dom().contains(k) implies
            new.parent.dom().contains(k) && new.parent[k] == t[i].parent[k] by { assert(old.parent.dom().contains(k)); }
        let n = choose|n: nat| descends(old.parent, n, old.note, start);
        grows(old.parent, new.parent, n, old.note, start);
        let m = choose|m: nat| descends(new.parent, m, new.note, old.note);
        joins(new.parent, m, n, new.note, old.note, start);
    }
}

/// The point of it all: once a save was confirmed (the note reached it), no database that
/// lacks it is ever accepted again, across any number of key replacements.
pub proof fn a_confirmed_save_is_never_silently_lost(t: Seq<World>, i: int, j: int)
    requires history(t), 0 <= i <= j < t.len(), accepted(t[j]),
    ensures follows(t[j], t[j].disk, t[i].note),
{
    the_checkpoint_never_goes_back(t, i, j);
    accepted_follows(t[j]);
    let (now, start) = (t[j], t[i].note);
    let n = choose|n: nat| descends(now.parent, n, now.note, start);
    let m = choose|m: nat| descends(now.parent, m, now.disk, now.note);
    joins(now.parent, m, n, now.disk, now.note, start);
}

/// Once a replacement is finished (the note reached the new vault), nothing built before it
/// opens again: not the old vault, whose keys leaked, nor an abandoned earlier attempt.
pub proof fn a_finished_replacement_is_never_undone(t: Seq<World>, i: int, j: int)
    requires history(t), 0 <= i <= j < t.len(), t[j].disk < t[i].note,
    ensures !accepted(t[j]),
{
    if accepted(t[j]) {
        a_confirmed_save_is_never_silently_lost(t, i, j);
        the_checkpoint_never_goes_back(t, i, j);
        let n = choose|n: nat| descends(t[j].parent, n, t[j].disk, t[i].note);
        links_go_back(t[j], n, t[j].disk, t[i].note);
    }
}

/// The disk is where the note says, one ordinary save ahead, or at the announced replacement.
pub open spec fn close(w: World) -> bool {
    ||| w.disk == w.note
    ||| w.announced is None && links(w).dom().contains(w.disk) && links(w)[w.disk] == w.note
    ||| w.announced == Some(w.disk)
}

/// And the other way round: crashes alone never lock the owner out.
pub proof fn crashes_never_lock_the_owner_out(t: Seq<World>, j: int)
    requires
        history(t), t[0].disk == t[0].note, 0 <= j < t.len(),
        forall|i: int| 0 <= i < t.len() - 1 ==> honest(#[trigger] t[i], t[i + 1]),
    ensures
        accepted(t[j]), close(t[j]),
    decreases j
{
    if j > 0 {
        crashes_never_lock_the_owner_out(t, j - 1);
        assert(honest(t[j - 1], t[j - 1 + 1]));
    }
    if t[j].disk != t[j].note && t[j].announced is None {
        assert(descends(links(t[j]), (MAX_CATCH_UP - 1) as nat, links(t[j])[t[j].disk], t[j].note));
    }
}

fn main() {}

} // verus!
