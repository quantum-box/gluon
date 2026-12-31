//! The recovery secret as something a person can write down and type back.
//! Crockford base32: no I, L, O or U, and look-alikes are accepted when typing.

use crate::{Key, RecoverySecret};
use sha2::{Digest, Sha256};
use vault_types::format::{CODE_PREFIX as PREFIX, label};
use vault_types::{Result, VaultError};
use zeroize::Zeroizing;

const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";
/// 32 secret bytes and 4 check bytes.
const RAW: usize = 36;
/// 288 bits in groups of 5, the last padded with two zero bits.
const CHARS: usize = 58;

/// The five bits at position `i`.
fn group(raw: &[u8], i: usize) -> u8 {
    let bit = i * 5;
    let high = u16::from(raw[bit / 8]) << 8;
    let low = raw.get(bit / 8 + 1).copied().map_or(0, u16::from);
    ((high | low) >> (11 - bit % 8) & 31) as u8
}

/// Puts five bits back. False if they do not fit, which means non-zero padding.
fn place(raw: &mut [u8], i: usize, five: u8) -> bool {
    let bit = i * 5;
    let v = u16::from(five) << (11 - bit % 8);
    raw[bit / 8] |= (v >> 8) as u8;
    match raw.get_mut(bit / 8 + 1) {
        Some(b) => *b |= v as u8,
        None => return v as u8 == 0,
    }
    true
}

fn value(c: u8) -> Option<u8> {
    let c = match c.to_ascii_uppercase() {
        b'O' => b'0',
        b'I' | b'L' => b'1',
        c => c,
    };
    ALPHABET.iter().position(|a| *a == c).map(|p| p as u8)
}

/// The bytes in groups of five characters, after the prefix.
pub(crate) fn write<const CHARS: usize>(prefix: &str, raw: &[u8]) -> Zeroizing<String> {
    let mut out = Zeroizing::new(String::with_capacity(prefix.len() + CHARS + CHARS / 5 + 2));
    out.push_str(prefix);
    for i in 0..CHARS {
        if i % 5 == 0 {
            out.push('-');
        }
        out.push(char::from(ALPHABET[usize::from(group(raw, i))]));
    }
    out
}

pub(crate) fn read<const RAW: usize, const CHARS: usize>(prefix: &str, typed: &str) -> Result<Zeroizing<[u8; RAW]>> {
    let bad = VaultError::CodeMistyped;
    if typed.len() > 256 {
        return Err(bad);
    }
    let mut out = Zeroizing::new([0; RAW]);
    let mut n = 0;
    for c in typed.bytes().filter(|c| !matches!(c, b'-' | b' ' | b'\r' | b'\n')) {
        let v = value(c).ok_or(bad)?;
        let fits = match prefix.as_bytes().get(n) {
            Some(p) => value(*p) == Some(v),
            None => n < prefix.len() + CHARS && place(&mut *out, n - prefix.len(), v),
        };
        if !fits {
            return Err(bad);
        }
        n += 1;
    }
    if n == prefix.len() + CHARS { Ok(out) } else { Err(bad) }
}

/// Catches typing mistakes. It is not protection against tampering.
pub(crate) fn check(label: &[u8], secret: &[u8]) -> [u8; 4] {
    let d = Sha256::new().chain_update(label).chain_update(secret).finalize();
    [d[0], d[1], d[2], d[3]]
}

impl Key<RecoverySecret> {
    /// For a person to store.
    pub fn to_code(&self) -> Zeroizing<String> {
        let mut raw = Zeroizing::new([0; RAW]);
        raw[..32].copy_from_slice(&*self.0);
        raw[32..].copy_from_slice(&check(label::RECOVERY_CODE, &*self.0));
        write::<CHARS>(PREFIX, &*raw)
    }

    pub fn from_code(typed: &str) -> Result<Self> {
        let raw = read::<RAW, CHARS>(PREFIX, typed)?;
        let mut key = Self::zero();
        key.0.copy_from_slice(&raw[..32]);
        if raw[32..] != check(label::RECOVERY_CODE, &*key.0) { Err(VaultError::CodeMistyped) } else { Ok(key) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::OsEntropy;

    #[test]
    fn codes_survive_being_typed_and_catch_mistakes() {
        for _ in 0..50 {
            let key: Key<RecoverySecret> = Key::generate(&OsEntropy).unwrap();
            let code = key.to_code();
            let typed = code.to_lowercase().replace('-', " ").replace('0', "o").replace('1', "l");
            assert!(Key::from_code(&typed).unwrap().0 == key.0);
            let bytes = code.as_bytes();
            for i in (0..bytes.len()).filter(|i| bytes[*i] != b'-') {
                let mut wrong = bytes.to_vec();
                wrong[i] = if wrong[i] == b'7' { b'8' } else { b'7' };
                assert!(Key::from_code(std::str::from_utf8(&wrong).unwrap()).is_err());
            }
            assert!(Key::from_code(&code[..code.len() - 1]).is_err());
            assert!(Key::from_code(&format!("{}0", *code)).is_err());
        }
        assert!(Key::from_code("").is_err());
    }
}

#[cfg(kani)]
mod proofs {
    use super::*;

    /// Every possible 36 bytes come back unchanged.
    #[kani::proof]
    #[kani::unwind(59)]
    fn reading_reverses_writing() {
        let raw: [u8; RAW] = kani::any();
        let mut out = [0u8; RAW];
        for i in 0..CHARS {
            assert!(place(&mut out, i, group(&raw, i)));
        }
        assert!(out == raw);
    }

    /// No two codes mean the same secret: non-zero padding is refused.
    #[kani::proof]
    fn padding_must_be_zero() {
        let five: u8 = kani::any();
        kani::assume(five < 32);
        let mut out = [0u8; RAW];
        assert!(place(&mut out, CHARS - 1, five) == (five & 3 == 0));
    }

    #[kani::proof]
    #[kani::unwind(33)]
    fn alphabet_is_unambiguous() {
        let v: u8 = kani::any();
        kani::assume(v < 32);
        assert!(value(ALPHABET[usize::from(v)]) == Some(v));
    }

    #[kani::proof]
    #[kani::unwind(33)]
    fn any_typed_byte_is_handled() {
        if let Some(v) = value(kani::any()) {
            assert!(v < 32);
        }
    }
}
