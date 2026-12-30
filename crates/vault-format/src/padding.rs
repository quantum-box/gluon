//! Hides how long a secret is. Small items all look the same; larger ones are rounded with
//! Padmé (Nikitin et al., 2019), which reveals only a coarse size for at most 12% overhead.

use vault_types::{Result, VaultError, limits};
use zeroize::Zeroizing;

const SMALLEST: usize = 1024;
const MARK: u8 = 0x80;

/// The stored size for `n` bytes, marker included.
pub(crate) const fn padded_len(n: usize) -> usize {
    if n <= SMALLEST {
        return SMALLEST;
    }
    let e = n.ilog2();
    let coarse = e - (e.ilog2() + 1);
    let mask = (1usize << coarse) - 1;
    (n + mask) & !mask
}

/// Content, one marker byte, then zeros.
pub fn pad(plain: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    pad_within(plain, limits::ITEM_PLAIN)
}

/// Accepts only what `pad` produces.
pub fn unpad(padded: &[u8]) -> Result<&[u8]> {
    unpad_within(padded, limits::ITEM_PLAIN)
}

/// `max` is for the padded content, and must itself be a size that padding produces.
pub fn pad_within(plain: &[u8], max: usize) -> Result<Zeroizing<Vec<u8>>> {
    if plain.len() >= max {
        return Err(VaultError::ResourceLimit);
    }
    let size = padded_len(plain.len() + 1);
    let mut out = Zeroizing::new(Vec::with_capacity(size));
    out.extend_from_slice(plain);
    out.push(MARK);
    out.resize(size, 0);
    Ok(out)
}

pub fn unpad_within(padded: &[u8], max: usize) -> Result<&[u8]> {
    let bad = VaultError::IntegrityFailure;
    if padded.len() > max {
        return Err(VaultError::ResourceLimit);
    }
    let end = padded.iter().rposition(|b| *b != 0).ok_or(bad)?;
    if padded[end] != MARK || padded_len(end + 1) != padded.len() { Err(bad) } else { Ok(&padded[..end]) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_size_is_reversible_and_bounded() {
        let sizes = (0..5000).chain((5000..limits::ITEM_PLAIN).step_by(7919)).chain([limits::ITEM_PLAIN - 1]);
        for n in sizes {
            let plain = vec![0x80; n];
            let p = pad(&plain).unwrap();
            assert!(p.len() > n && p.len() <= limits::ITEM_PLAIN);
            assert!(p.len() == SMALLEST || p.len() * 100 <= (n + 1) * 112);
            assert!(unpad(&p).unwrap() == plain);
        }
        assert!(pad(&vec![0; limits::ITEM_PLAIN]).is_err());
    }

    #[test]
    fn ordinary_items_are_indistinguishable_by_length() {
        assert_eq!(pad(b"").unwrap().len(), pad(&[1; 1000]).unwrap().len());
    }

    #[test]
    fn altered_padding_is_refused() {
        let good = pad(b"dummy").unwrap();
        for i in 5..good.len() {
            let mut b = good.clone();
            b[i] ^= 1;
            assert!(unpad(&b).is_err());
        }
        assert!(unpad(&good[..good.len() - 1]).is_err());
        assert!(unpad(&[]).is_err() && unpad(&[0; 1024]).is_err());
    }
}
