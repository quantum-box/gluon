//! One-time codes (RFC 6238) and the ways sites hand out their seeds.

use hkdf::hmac::{Hmac, Mac};
use sha1::{Digest as _, Sha1};
use sha2::{Sha256, Sha512};
use vault_format::{Totp, TotpHash};
use zeroize::{Zeroize, Zeroizing};

/// The code for a moment in Unix seconds, and how many seconds it stays valid.
/// None if the settings are not ones the format would store.
pub fn totp_code(t: &Totp, now: u64) -> Option<(Zeroizing<String>, u64)> {
    let period = Some(t.period).filter(|p| *p > 0)?;
    let modulus = 10u32.checked_pow(u32::try_from(t.digits).ok().filter(|d| (6..=8).contains(d))?)?;
    let counter = (now / period).to_be_bytes();
    macro_rules! mac {
        ($hash:ty) => {{
            let mac = <Hmac<$hash> as Mac>::new_from_slice(&t.seed).expect("HMAC takes any key length");
            Zeroizing::new(mac.chain_update(counter).finalize().into_bytes().to_vec())
        }};
    }
    let h = match t.hash {
        TotpHash::Sha1 => mac!(Sha1),
        TotpHash::Sha256 => mac!(Sha256),
        TotpHash::Sha512 => mac!(Sha512),
    };
    let at = usize::from(h.last()? & 15);
    let word: [u8; 4] = h.get(at..at + 4)?.try_into().ok()?;
    let n = (u32::from_be_bytes(word) & 0x7fff_ffff) % modulus;
    Some((Zeroizing::new(format!("{n:0width$}", width = t.digits as usize)), period - now % period))
}

/// Takes an `otpauth://totp/...` link, or the bare base32 seed a site shows as text.
/// Refuses anything it does not fully understand: a wrong code would only be noticed at sign-in.
pub fn parse_totp(text: &str) -> Option<Totp> {
    let text = text.trim();
    let is_link = text.get(..10).is_some_and(|s| s.eq_ignore_ascii_case("otpauth://"));
    if !is_link {
        return base32(text).map(Totp::new);
    }
    let rest = &text[10..];
    if !rest.get(..5).is_some_and(|s| s.eq_ignore_ascii_case("totp/")) {
        return None; // counter-based codes need a counter that is written back
    }
    let query = rest.split_once('?')?.1.split('#').next()?;
    let (mut seed, mut hash, mut digits, mut period) = (None, None, None, None);
    let once = |known: bool| known.then_some(()); // a repeated setting is ambiguous
    for (name, value) in query.split('&').filter_map(|p| p.split_once('=')) {
        let value = percent_decode(value)?;
        match name.to_ascii_lowercase().as_str() {
            "secret" => once(seed.replace(base32(&value)?).is_none())?,
            "algorithm" => {
                let h = match value.to_ascii_uppercase().replace('-', "").as_str() {
                    "SHA1" => TotpHash::Sha1,
                    "SHA256" => TotpHash::Sha256,
                    "SHA512" => TotpHash::Sha512,
                    _ => return None,
                };
                once(hash.replace(h).is_none())?;
            }
            "digits" => once(digits.replace(value.parse().ok().filter(|d| (6..=8).contains(d))?).is_none())?,
            "period" => once(period.replace(value.parse().ok().filter(|p| (1..=3600).contains(p))?).is_none())?,
            _ => {} // issuer, image and the like change nothing
        }
    }
    let mut t = Totp::new(seed?);
    t.hash = hash.unwrap_or(t.hash);
    t.digits = digits.unwrap_or(t.digits);
    t.period = period.unwrap_or(t.period);
    Some(t)
}

fn percent_decode(s: &str) -> Option<Zeroizing<String>> {
    let mut out = Zeroizing::new(Vec::with_capacity(s.len()));
    let mut b = s.bytes();
    while let Some(c) = b.next() {
        out.push(match c {
            b'%' => {
                let mut hex = || char::from(b.next()?).to_digit(16);
                (hex()? * 16 + hex()?) as u8
            }
            c => c,
        });
    }
    std::str::from_utf8(&out).ok().map(|s| Zeroizing::new(s.into()))
}

/// RFC 4648 base32, as people type it: any case, with spaces or dashes, with or without padding.
fn base32(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(s.len());
    let (mut bits, mut have) = (0u32, 0);
    let mut ok = true;
    for c in s.trim_end_matches('=').bytes().filter(|c| !matches!(c, b' ' | b'-')) {
        let five = match c.to_ascii_uppercase() {
            c @ b'A'..=b'Z' => c - b'A',
            c @ b'2'..=b'7' => c - b'2' + 26,
            _ => {
                ok = false;
                break;
            }
        };
        bits = (bits << 5) | u32::from(five);
        have += 5;
        if have >= 8 {
            have -= 8;
            out.push((bits >> have) as u8);
            bits &= (1 << have) - 1;
        }
    }
    if !ok || out.is_empty() {
        out.zeroize();
        return None;
    }
    Some(out)
}

/// Only for asking about a password by the name that lists of leaked ones have for it. Protects nothing.
pub fn sha1(data: &[u8]) -> [u8; 20] {
    Sha1::digest(data).into()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Appendix B of RFC 6238.
    #[test]
    fn codes_match_the_standard() {
        let digits = b"1234567890".repeat(7);
        let cases = [
            (59, "94287082", "46119246", "90693936"),
            (1_111_111_109, "07081804", "68084774", "25091201"),
            (1_111_111_111, "14050471", "67062674", "99943326"),
            (1_234_567_890, "89005924", "91819424", "93441116"),
            (2_000_000_000, "69279037", "90698825", "38618901"),
            (20_000_000_000, "65353130", "77737706", "47863826"),
        ];
        for (now, one, two, five) in cases {
            for (hash, size, want) in [(TotpHash::Sha1, 20, one), (TotpHash::Sha256, 32, two), (TotpHash::Sha512, 64, five)] {
                let mut t = Totp::new(digits[..size].to_vec());
                (t.hash, t.digits) = (hash, 8);
                let (code, left) = totp_code(&t, now).unwrap();
                assert_eq!((code.as_str(), left), (want, 30 - now % 30));
            }
        }
    }

    #[test]
    fn links_and_bare_seeds_are_understood() {
        let t = parse_totp("otpauth://totp/Dummy:me%40example.test?secret=JBSWY3DPEHPK3PXP&issuer=Dummy&algorithm=SHA256&digits=8&period=60").unwrap();
        assert!(t.seed == b"Hello!\xDE\xAD\xBE\xEF" && (t.hash, t.digits, t.period) == (TotpHash::Sha256, 8, 60));
        let t = parse_totp(" jbsw y3dp-ehpk 3pxp== ").unwrap();
        assert!(t.seed == b"Hello!\xDE\xAD\xBE\xEF" && (t.hash, t.digits, t.period) == (TotpHash::Sha1, 6, 30));
        assert!(parse_totp("otpauth://totp/x?secret=JBSWY3DPEHPK3PXP%3D").is_some());
    }

    #[test]
    fn anything_unclear_is_refused() {
        for bad in [
            "", "====", "JBSW1", "秘密", "otpauth://totp/x", "otpauth://totp/x?issuer=a",
            "otpauth://hotp/x?secret=JBSWY3DPEHPK3PXP&counter=1",
            "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&algorithm=MD5",
            "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&digits=5",
            "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&period=0",
            "otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&secret=JBSWY3DP",
            "otpauth://totp/x?secret=%4",
        ] {
            assert!(parse_totp(bad).is_none(), "{bad}");
        }
    }
}
