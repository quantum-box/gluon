//! What may protect a vault. A stolen file can be guessed at forever, so weak choices are refused.

use vault_crypto::{Entropy, random};
use vault_types::{Result, limits};
use zeroize::Zeroizing;

/// The EFF large word list (CC BY 3.0, https://www.eff.org/dice): 7776 distinct words.
const WORDS: &str = include_str!("words.txt");
const COUNT: u32 = 7776;
const SHORTEST: usize = 12;

/// 0 (guessed at once) to 4, and whether it is good enough.
pub fn check(password: &str) -> (u8, bool) {
    if password.len() > limits::PASSWORD {
        return (0, false);
    }
    let score = u8::from(zxcvbn::zxcvbn(password, &["gluon", "vlt"]).score());
    (score, score >= 3 && password.chars().count() >= SHORTEST)
}

/// Six random words, to be joined by "-": 77 bits, and easier to keep in mind than what people make up.
/// Given one by one, because a few of them have a "-" of their own.
pub fn passphrase(rng: &dyn Entropy) -> Result<[Zeroizing<String>; 6]> {
    let words: Vec<&str> = WORDS.lines().collect();
    let mut out: [Zeroizing<String>; 6] = Default::default();
    for word in &mut out {
        // Values past the last full round would favour the first words.
        let n = loop {
            let n = u32::from_le_bytes(random(rng)?);
            if n < u32::MAX - u32::MAX % COUNT {
                break n % COUNT;
            }
        };
        **word = words[n as usize].into();
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use vault_crypto::OsEntropy;

    #[test]
    fn weak_choices_are_refused() {
        for weak in ["", "a", "password1234", "aaaaaaaaaaaaaaaa", "qwertyuiopasdf", "K7#pQ2!x"] {
            assert!(!check(weak).1, "{weak}");
        }
        assert!(!check(&"long enough? ".repeat(100)).1);
    }

    #[test]
    fn suggestions_are_varied_and_accepted() {
        let mut list: Vec<&str> = WORDS.lines().collect();
        assert_eq!(list.len(), COUNT as usize);
        list.sort_unstable();
        list.dedup();
        assert_eq!(list.len(), COUNT as usize);
        let joined = || passphrase(&OsEntropy).unwrap().each_ref().map(|w| w.as_str()).join("-");
        let (a, b) = (joined(), joined());
        assert!(a != b && check(&a) == (4, true));
    }
}
