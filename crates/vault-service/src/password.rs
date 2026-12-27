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

/// Whether a program may get to try guesses against it, at about a hundred million an hour. `known` is what
/// others may know, such as the user name.
pub fn is_unguessable(secret: &str, known: &[&str]) -> bool {
    zxcvbn::zxcvbn(secret, known).guesses() >= 100_000_000_000_000
}

/// Six random words: 77 bits, and easier to keep in mind than what people make up.
pub fn passphrase(rng: &dyn Entropy) -> Result<Zeroizing<String>> {
    let words: Vec<&str> = WORDS.lines().collect();
    let mut out = Zeroizing::new(String::with_capacity(96));
    for i in 0..6 {
        // Values past the last full round would favour the first words.
        let n = loop {
            let n = u32::from_le_bytes(random(rng)?);
            if n < u32::MAX - u32::MAX % COUNT {
                break n % COUNT;
            }
        };
        if i > 0 {
            out.push('-');
        }
        out.push_str(words[n as usize]);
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
    fn only_what_nobody_can_guess_may_be_tried() {
        for weak in ["83920174", "839201746552", "correct horse", "password1234password", "Summer2026!!", "secret-1", &"q8Zr-".repeat(800), "someone@example.test1"] {
            assert!(!is_unguessable(weak, &["someone@example.test"]), "{weak}");
        }
        let mut long = String::new();
        while long.len() < 4000 {
            long += &passphrase(&OsEntropy).unwrap();
        }
        for strong in ["ghp_x7Kq2mVt9RbZ4wLs", "0f9c1a77e24b48d3a6c05e81b7d2943f", &long] {
            assert!(is_unguessable(strong, &["someone@example.test"]), "{strong}");
        }
        assert!(is_unguessable(&passphrase(&OsEntropy).unwrap(), &[]));
    }

    #[test]
    fn suggestions_are_varied_and_accepted() {
        let mut list: Vec<&str> = WORDS.lines().collect();
        assert_eq!(list.len(), COUNT as usize);
        list.sort_unstable();
        list.dedup();
        assert_eq!(list.len(), COUNT as usize);
        let (a, b) = (passphrase(&OsEntropy).unwrap(), passphrase(&OsEntropy).unwrap());
        assert!(*a != *b && check(&a) == (4, true));
    }
}
