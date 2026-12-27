//! Decisions with no I/O and no keys, kept apart so they can be proved for every input.

use vault_types::{Result, VaultError};

/// Writes stop while the checkpoint is known to be behind, but a save the system reported as done
/// can still vanish in a power cut. This many vanished saves are survived, not more.
pub const MAX_CATCH_UP: usize = 4;

/// Accepts `head` only if parent links lead from it back to `known`.
/// `parent` must authenticate each link; a plain counter would prove nothing.
///
/// Verus proves this body for histories of any size; see verification/verus/anchor.rs.
pub fn require_successor<D: Copy + PartialEq>(head: D, known: D, mut parent: impl FnMut(D) -> Result<Option<D>>) -> Result<()> {
    let mut at = head;
    for _i in 0..MAX_CATCH_UP + 1 {
        if at == known {
            return Ok(());
        }
        match parent(at)? {
            Some(p) => at = p,
            None => break,
        }
    }
    Err(VaultError::RollbackRejected)
}

/// What an unlocked database is, compared with the checkpoint.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Standing {
    Current,
    /// Still the old vault although a replacement was announced: it stopped early, or someone
    /// put the old one back. These cannot be told apart, so the owner has to be told.
    Interrupted,
    /// Exactly the announced replacement.
    Replacement,
}

/// `known`, `next` and `found` are each a vault's identity and state.
/// While a replacement is announced nothing may be written, so only two exact states are legitimate.
pub fn standing<T: Copy + PartialEq>(known: T, next: Option<T>, found: T, follows: impl FnOnce() -> Result<()>) -> Result<Standing> {
    match next {
        Some(n) if found == n => Ok(Standing::Replacement),
        Some(_) if found == known => Ok(Standing::Interrupted),
        Some(_) => Err(VaultError::RollbackRejected),
        None => {
            follows()?;
            Ok(Standing::Current)
        }
    }
}

/// A session is valid for one unlock of one running instance.
pub fn session_is_current(unlocked: bool, session: (&[u8; 16], u64), now: (&[u8; 16], u64)) -> bool {
    unlocked && session.0 == now.0 && session.1 == now.1
}

/// Never wraps: a reused number would revive an old session.
pub fn next_generation(g: u64) -> Result<u64> {
    g.checked_add(1).ok_or(VaultError::ResourceLimit)
}

#[cfg(kani)]
mod proofs {
    use super::*;

    const N: usize = 6;

    fn history() -> [Option<u8>; N] {
        let h: [Option<u8>; N] = kani::any();
        for p in h.iter().flatten() {
            kani::assume(usize::from(*p) < N);
        }
        h
    }

    /// For every history, including looped and forged ones: accepted exactly when
    /// `known` is `head` or one of its first MAX_CATCH_UP ancestors.
    #[kani::proof]
    #[kani::unwind(8)]
    fn accepts_exactly_true_successors() {
        let h = history();
        let (head, known): (u8, u8) = (kani::any(), kani::any());
        kani::assume(usize::from(head) < N && usize::from(known) < N);
        let accepted = require_successor(head, known, |d| Ok(h[usize::from(d)])).is_ok();
        let (mut at, mut reachable) = (Some(head), false);
        for _ in 0..=MAX_CATCH_UP {
            reachable |= at == Some(known);
            at = at.and_then(|d| h[usize::from(d)]);
        }
        assert!(accepted == reachable);
    }

    /// A link that cannot be authenticated never leads to acceptance.
    #[kani::proof]
    #[kani::unwind(8)]
    fn a_bad_link_is_never_accepted() {
        let (head, known): (u8, u8) = (kani::any(), kani::any());
        let good: [bool; MAX_CATCH_UP + 1] = kani::any();
        let next: [u8; MAX_CATCH_UP + 1] = kani::any();
        let (mut i, mut failed) = (0, false);
        let r = require_successor(head, known, |_| {
            let k = i;
            i += 1;
            if good[k] { Ok(Some(next[k])) } else { failed = true; Err(VaultError::IntegrityFailure) }
        });
        assert!(!(failed && r.is_ok()));
    }

    /// While a replacement is announced, exactly two states open, and the link check cannot add more.
    #[kani::proof]
    fn only_the_announced_vault_can_replace_this_one() {
        let (known, found): ([u8; 2], [u8; 2]) = (kani::any(), kani::any());
        let (next, linked): (Option<[u8; 2]>, bool) = (kani::any(), kani::any());
        let r = standing(known, next, found, || if linked { Ok(()) } else { Err(VaultError::RollbackRejected) });
        match next {
            None => assert!(r.is_ok() == linked && r != Ok(Standing::Replacement) && r != Ok(Standing::Interrupted)),
            Some(n) => {
                assert!(r.is_ok() == (found == n || found == known));
                assert!((r == Ok(Standing::Replacement)) == (found == n));
            }
        }
    }

    #[kani::proof]
    #[kani::unwind(18)]
    fn no_session_outlives_a_lock() {
        let (instance, other): ([u8; 16], [u8; 16]) = (kani::any(), kani::any());
        let (g, unlocked): (u64, bool) = (kani::any(), kani::any());
        if let Ok(next) = next_generation(g) {
            assert!(next > g);
            assert!(!session_is_current(unlocked, (&instance, g), (&instance, next)));
        }
        assert!(!session_is_current(false, (&instance, g), (&instance, g)));
        if other != instance {
            assert!(!session_is_current(unlocked, (&instance, g), (&other, g)));
        }
    }
}
