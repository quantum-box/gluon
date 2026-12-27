//! Whether a rule still allows a use. What a rule allows is checked where it is used.

use std::collections::HashMap;
use vault_format::Rule;
use vault_types::RuleId;

const HOUR: u64 = 60 * 60;

/// The uses of the last hour, in seconds of a clock that only goes forward. Kept in memory across locks:
/// opening the vault again must not start a new count. A new process starts from nothing, but it cannot
/// open the vault without the master password.
#[derive(Default)]
pub struct Uses(HashMap<RuleId, Vec<u64>>);

impl Uses {
    /// Counts one more use, or refuses it. Any hour is meant, not one by the clock on the wall.
    pub fn count(&mut self, rule: &Rule, now: u64) -> bool {
        // A clock that went back anyway makes a use look new, never old.
        self.0.retain(|_, times| {
            times.retain(|t| now.saturating_sub(*t) < HOUR);
            !times.is_empty()
        });
        let times = self.0.entry(rule.id).or_default();
        let allowed = (times.len() as u64) < rule.per_hour;
        if allowed {
            times.push(now);
        }
        allowed
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use vault_format::Allows;

    fn rule(id: u8, per_hour: u64) -> Rule {
        Rule { id: RuleId([id; 16]), name: "dummy".into(), per_hour, allows: Allows::SignGit }
    }

    #[test]
    fn any_hour_holds_no_more_than_allowed() {
        let (mut uses, r) = (Uses::default(), rule(1, 3));
        assert!([0, 1800, 3599].map(|t| uses.count(&r, t)).iter().all(|y| *y));
        assert!(!uses.count(&r, 3599));
        // Only the first one is an hour old. Refused ones do not count.
        assert_eq!([3600, 3600, 5399, 5400, 5400].map(|t| uses.count(&r, t)), [true, false, false, true, false]);
        let mut given = Vec::new();
        let mut uses = Uses::default();
        for t in (0..20_000).step_by(7) {
            if uses.count(&r, t) {
                given.push(t);
            }
        }
        assert!(given.windows(4).all(|w| w[3] - w[0] >= HOUR), "never four in one hour");
        assert!(given.len() >= 15);
    }

    #[test]
    fn rules_are_counted_apart_and_a_changed_one_goes_on() {
        let mut uses = Uses::default();
        assert!(uses.count(&rule(1, 1), 5) && uses.count(&rule(2, 1), 5));
        assert!(!uses.count(&rule(1, 1), 6));
        assert!(uses.count(&rule(1, 2), 6), "the one before still counts");
        assert!(!uses.count(&rule(1, 2), 7));
    }

    #[test]
    fn a_clock_that_goes_back_gives_nothing_away() {
        let (mut uses, r) = (Uses::default(), rule(1, 1));
        assert!(uses.count(&r, 10_000));
        assert!(!uses.count(&r, 0) && !uses.count(&r, 10_001));
    }
}
