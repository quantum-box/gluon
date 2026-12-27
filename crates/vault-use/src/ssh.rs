//! The SSH agent protocol, cut down to what git needs: listing keys, and signatures by Ed25519 for git.
//! Everything else is refused, above all a login to a server, which is signed by the same keys.

use base64ct::{Base64, Encoding};
use ring::signature::{Ed25519KeyPair, KeyPair};
use vault_crypto::{Entropy, random};
use vault_types::{Result, VaultError};
use zeroize::Zeroizing;

/// The one answer to everything that is refused. It never says why.
pub const REFUSED: [u8; 1] = [5];
const KEYS_WANTED: u8 = 11;
const KEYS: u8 = 12;
const SIGNATURE_WANTED: u8 = 13;
const SIGNATURE: u8 = 14;
const ED25519: &[u8] = b"ssh-ed25519";

#[derive(PartialEq, Eq, Debug)]
pub enum Asked<'a> {
    Keys,
    Signature { key: &'a [u8], data: &'a [u8] },
}

impl<'a> Asked<'a> {
    /// None for every other message, for flags, and for anything left over.
    pub fn read(message: &'a [u8]) -> Option<Self> {
        let (kind, rest) = message.split_first()?;
        let mut r = Wire(rest);
        let asked = match *kind {
            KEYS_WANTED => Self::Keys,
            SIGNATURE_WANTED => {
                let (key, data) = (r.string()?, r.string()?);
                // No flag has a meaning for Ed25519.
                if r.u32()? != 0 {
                    return None;
                }
                Self::Signature { key, data }
            }
            _ => return None,
        };
        r.0.is_empty().then_some(asked)
    }
}

/// The comment is the same for all: names of items are nobody's business.
pub fn keys(all: &[Vec<u8>]) -> Vec<u8> {
    let mut out = vec![KEYS];
    out.extend((all.len() as u32).to_be_bytes());
    for key in all {
        string(&mut out, key);
        string(&mut out, b"Gluon");
    }
    out
}

/// Data that is certainly a signature for git and nothing else.
pub struct ForGit<'a>(&'a [u8]);

impl<'a> ForGit<'a> {
    /// Compares with the only two things that may stand before the hash, so whatever passes is exactly what
    /// we would have written ourselves. See `PROTOCOL.sshsig` in OpenSSH.
    pub fn read(data: &'a [u8]) -> Option<Self> {
        let fits = [(&b"sha256"[..], 32), (b"sha512", 64)].into_iter().any(|(hash, size): (_, usize)| {
            let mut head = b"SSHSIG".to_vec();
            for part in [b"git", &b""[..], hash] {
                string(&mut head, part);
            }
            head.extend((size as u32).to_be_bytes());
            data.starts_with(&head) && data.len() == head.len() + size
        });
        fits.then_some(Self(data))
    }
}

/// An Ed25519 key. In a box, because memory that is given back is wiped.
pub struct Signer(Box<Ed25519KeyPair>);

impl Signer {
    /// Reads what `ssh-keygen` writes and what 1Password exports. None for a key of another kind, one with a
    /// passphrase, or one that does not belong to the public key beside it.
    pub fn read(text: &str) -> Option<Self> {
        let mut lines = text.trim().lines().map(str::trim);
        let kind = lines.next()?.strip_prefix("-----BEGIN ")?.strip_suffix("-----")?;
        let mut body = Zeroizing::new(String::with_capacity(text.len()));
        let mut end = lines.next()?;
        for line in lines {
            body.push_str(end);
            end = line;
        }
        if end.strip_prefix("-----END ")?.strip_suffix("-----")? != kind {
            return None;
        }
        let bytes = Zeroizing::new(Base64::decode_vec(&body).ok()?);
        let pair = match kind {
            "OPENSSH PRIVATE KEY" => openssh(&bytes)?,
            "PRIVATE KEY" => pkcs8(&bytes)?,
            _ => return None,
        };
        Some(Self(Box::new(pair)))
    }

    /// The public key as SSH sends it.
    pub fn key(&self) -> Vec<u8> {
        public(self.0.public_key().as_ref())
    }

    /// The public key as git and GitHub want it.
    pub fn line(&self) -> String {
        format!("ssh-ed25519 {}", Base64::encode_string(&self.key()))
    }

    /// The whole answer. There is no way to sign anything else.
    pub fn sign(&self, data: &ForGit<'_>) -> Vec<u8> {
        let mut signature = Vec::new();
        string(&mut signature, ED25519);
        string(&mut signature, self.0.sign(data.0).as_ref());
        let mut out = vec![SIGNATURE];
        string(&mut out, &signature);
        out
    }
}

/// A new key, as `ssh-keygen` would write it without a passphrase.
pub fn new_key(rng: &dyn Entropy) -> Result<Zeroizing<String>> {
    let seed = Zeroizing::new(random::<32>(rng)?);
    let pair = Ed25519KeyPair::from_seed_unchecked(&*seed).map_err(|_| VaultError::RandomUnavailable)?;
    let key = pair.public_key().as_ref();
    // Only tells a right passphrase from a wrong one, and there is none.
    let check = random::<4>(rng)?;
    let mut inner = Zeroizing::new(Vec::with_capacity(256));
    inner.extend([check, check].concat());
    string(&mut inner, ED25519);
    string(&mut inner, key);
    string(&mut inner, &Zeroizing::new([&seed[..], key].concat()));
    string(&mut inner, b"");
    for n in 1.. {
        if inner.len().is_multiple_of(8) {
            break;
        }
        inner.push(n);
    }
    let mut all = Zeroizing::new(Vec::with_capacity(512));
    all.extend(MAGIC);
    for part in [&b"none"[..], b"none", b""] {
        string(&mut all, part);
    }
    all.extend(1u32.to_be_bytes());
    string(&mut all, &public(key));
    string(&mut all, &inner);
    let body = Zeroizing::new(Base64::encode_string(&all));
    let mut text = Zeroizing::new(String::with_capacity(1024));
    text.push_str("-----BEGIN OPENSSH PRIVATE KEY-----\n");
    for (i, c) in body.chars().enumerate() {
        if i > 0 && i.is_multiple_of(70) {
            text.push('\n');
        }
        text.push(c);
    }
    text.push_str("\n-----END OPENSSH PRIVATE KEY-----\n");
    Ok(text)
}

const MAGIC: &[u8] = b"openssh-key-v1\0";

fn openssh(bytes: &[u8]) -> Option<Ed25519KeyPair> {
    let mut r = Wire(bytes.strip_prefix(MAGIC)?);
    if [r.string()?, r.string()?, r.string()?] != [&b"none"[..], b"none", b""] || r.u32()? != 1 {
        return None; // with a passphrase, or more than one key
    }
    let (outer, mut inner) = (r.string()?, Wire(r.string()?));
    if !r.0.is_empty() || inner.u32()? != inner.u32()? || inner.string()? != ED25519 {
        return None;
    }
    let (key, both, _comment) = (inner.string()?, inner.string()?, inner.string()?);
    let (seed, again) = both.split_at_checked(32)?;
    if again != key || outer != public(key) || !inner.0.iter().zip(1..8).all(|(b, n)| *b == n) || inner.0.len() > 7 {
        return None;
    }
    Ed25519KeyPair::from_seed_and_public_key(seed, key).ok()
}

/// RFC 8410: the plain form, and the one that holds the public key as well.
fn pkcs8(bytes: &[u8]) -> Option<Ed25519KeyPair> {
    const PLAIN: [u8; 16] = [0x30, 0x2e, 2, 1, 0, 0x30, 5, 6, 3, 0x2b, 0x65, 0x70, 4, 0x22, 4, 0x20];
    const WITH_PUBLIC: [u8; 16] = [0x30, 0x51, 2, 1, 1, 0x30, 5, 6, 3, 0x2b, 0x65, 0x70, 4, 0x22, 4, 0x20];
    let (head, rest) = bytes.split_at_checked(16)?;
    let (seed, rest) = rest.split_at_checked(32)?;
    if head == PLAIN && rest.is_empty() {
        return Ed25519KeyPair::from_seed_unchecked(seed).ok();
    }
    let key = rest.strip_prefix(&[0x81, 0x21, 0])?;
    if head == WITH_PUBLIC { Ed25519KeyPair::from_seed_and_public_key(seed, key).ok() } else { None }
}

fn public(key: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    string(&mut out, ED25519);
    string(&mut out, key);
    out
}

fn string(out: &mut Vec<u8>, s: &[u8]) {
    out.extend((s.len() as u32).to_be_bytes());
    out.extend(s);
}

struct Wire<'a>(&'a [u8]);

impl<'a> Wire<'a> {
    fn u32(&mut self) -> Option<u32> {
        let (n, rest) = self.0.split_first_chunk()?;
        self.0 = rest;
        Some(u32::from_be_bytes(*n))
    }
    fn string(&mut self) -> Option<&'a [u8]> {
        let n = usize::try_from(self.u32()?).ok()?;
        let (s, rest) = self.0.split_at_checked(n)?;
        self.0 = rest;
        Some(s)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{ED25519 as VERIFY, UnparsedPublicKey};
    use vault_crypto::OsEntropy;

    fn data(namespace: &[u8], reserved: &[u8], hash: &[u8], digest: &[u8]) -> Vec<u8> {
        let mut out = b"SSHSIG".to_vec();
        for s in [namespace, reserved, hash, digest] {
            string(&mut out, s);
        }
        out
    }
    fn wanted(key: &[u8], data: &[u8], flags: u32) -> Vec<u8> {
        let mut m = vec![SIGNATURE_WANTED];
        string(&mut m, key);
        string(&mut m, data);
        m.extend(flags.to_be_bytes());
        m
    }

    #[test]
    fn only_the_one_form_of_a_git_signature_passes() {
        let good = [data(b"git", b"", b"sha256", &[7; 32]), data(b"git", b"", b"sha512", &[7; 64])];
        assert!(good.iter().all(|d| ForGit::read(d).is_some()));
        for d in &good {
            // Every change before the hash is refused, and so is every other length.
            let head = d.len() - if d.len() > 80 { 64 } else { 32 };
            for i in 0..head * 8 {
                let mut b = d.clone();
                b[i / 8] ^= 1 << (i % 8);
                assert!(ForGit::read(&b).is_none(), "{i}");
            }
            assert!((0..d.len()).all(|n| ForGit::read(&d[..n]).is_none()));
            assert!(ForGit::read(&[&d[..], &[0]].concat()).is_none());
        }
        // What a login to a server signs (RFC 4252): the session, then what is asked for.
        let mut login = Vec::new();
        string(&mut login, &[9; 32]);
        login.push(50);
        for s in [&b"git"[..], b"ssh-connection", b"publickey"] {
            string(&mut login, s);
        }
        for bad in [
            login,
            data(b"file", b"", b"sha512", &[7; 64]),
            data(b"git\0", b"", b"sha512", &[7; 64]),
            data(b"", b"", b"sha512", &[7; 64]),
            data(b"git", b"x", b"sha512", &[7; 64]),
            data(b"git", b"", b"sha1", &[7; 20]),
            data(b"git", b"", b"sha256", &[7; 64]),
            data(b"git", b"", b"sha512", &[7; 32]),
            Vec::new(),
        ] {
            assert!(ForGit::read(&bad).is_none());
        }
    }

    #[test]
    fn only_two_messages_are_understood_and_only_whole() {
        assert_eq!(Asked::read(&[11]), Some(Asked::Keys));
        let good = wanted(b"key", b"data", 0);
        assert_eq!(Asked::read(&good), Some(Asked::Signature { key: b"key", data: b"data" }));
        assert!((0..good.len()).all(|n| Asked::read(&good[..n]).is_none()));
        for bad in [&[11, 0][..], &[&good[..], &[0]].concat(), &[13, 0xff, 0xff, 0xff, 0xff, 1]] {
            assert!(Asked::read(bad).is_none());
        }
        assert!((0..32).all(|bit| Asked::read(&wanted(b"key", b"data", 1 << bit)).is_none()));
        // Adding, removing, locking, smartcards, extensions, and the old protocol.
        for kind in (0..=255).filter(|k| ![11, 13].contains(k)) {
            assert!(Asked::read(&[kind]).is_none());
            assert!(Asked::read(&[&[kind], &good[1..]].concat()).is_none());
        }
    }

    /// The first test of RFC 8032, in the form that 1Password exports.
    const PLAIN: &str = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIJ1hsZ3v/VpguoRK9JLsLMREScVpezJpGXA7rAMcrn9g\n-----END PRIVATE KEY-----\n";

    #[test]
    fn a_key_from_1password_is_read() {
        let s = Signer::read(PLAIN).unwrap();
        let known = [
            0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a, 0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23,
            0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a,
        ];
        assert_eq!(s.key()[19..], known);
        let both = |key: &[u8]| {
            let mut b = Base64::decode_vec(PLAIN.lines().nth(1).unwrap()).unwrap();
            (b[1], b[4]) = (0x51, 1);
            b.extend([0x81, 0x21, 0]);
            b.extend(key);
            Signer::read(&format!("-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----", Base64::encode_string(&b)))
        };
        assert_eq!(both(&known).unwrap().key(), s.key());
        assert!(both(&[1; 32]).is_none(), "the public key is of another one");
    }

    #[test]
    fn a_new_key_is_read_again_and_signs() {
        let text = new_key(&OsEntropy).unwrap();
        let (s, other) = (Signer::read(&text).unwrap(), Signer::read(&new_key(&OsEntropy).unwrap()).unwrap());
        assert!(s.key() != other.key());
        let d = data(b"git", b"", b"sha512", &[7; 64]);
        let reply = s.sign(&ForGit::read(&d).unwrap());
        let mut r = Wire(&reply[1..]);
        let mut inner = Wire(r.string().unwrap());
        assert!(reply[0] == 14 && r.0.is_empty() && inner.string().unwrap() == ED25519);
        let signature = inner.string().unwrap();
        assert!(inner.0.is_empty());
        UnparsedPublicKey::new(&VERIFY, &s.key()[19..]).verify(&d, signature).unwrap();
        assert!(UnparsedPublicKey::new(&VERIFY, &other.key()[19..]).verify(&d, signature).is_err());
        assert_eq!(keys(&[s.key()]).len(), 1 + 4 + 4 + 51 + 4 + 5);
    }

    /// Any change that is not refused must leave the same key.
    #[test]
    fn a_damaged_key_is_refused() {
        let text = new_key(&OsEntropy).unwrap();
        let good = Signer::read(&text).unwrap().key();
        let bytes = Base64::decode_vec(&text.lines().filter(|l| !l.starts_with('-')).collect::<String>()).unwrap();
        for i in 0..bytes.len() * 8 {
            let mut b = bytes.clone();
            b[i / 8] ^= 1 << (i % 8);
            let text = format!("-----BEGIN OPENSSH PRIVATE KEY-----\n{}\n-----END OPENSSH PRIVATE KEY-----", Base64::encode_string(&b));
            if let Some(s) = Signer::read(&text) {
                assert_eq!(s.key(), good, "bit {i}");
            }
        }
        for bad in ["", "ssh-ed25519 AAAA", &text[..text.len() - 30], &text.replace("OPENSSH", "RSA"), &text.replacen("OPENSSH", "", 1), &text.replace("END OPENSSH", "END")] {
            assert!(Signer::read(bad).is_none());
        }
        for n in 0..text.trim().len() {
            assert!(Signer::read(&text[..n]).is_none());
        }
    }

    /// The real program reads our keys, and we read its keys. One with a passphrase or of another kind is refused.
    #[test]
    fn ssh_keygen_agrees() {
        use std::process::{Command, Stdio};
        let dir = tempfile::tempdir().unwrap();
        let keygen = |args: &[&str]| {
            let o = Command::new("/usr/bin/ssh-keygen").args(args).current_dir(&dir).env("HOME", dir.path()).stdin(Stdio::null()).output().unwrap();
            assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
            String::from_utf8(o.stdout).unwrap()
        };
        let ours = new_key(&OsEntropy).unwrap();
        let file = dir.path().join("ours");
        std::fs::write(&file, &*ours).unwrap();
        std::fs::set_permissions(&file, std::os::unix::fs::PermissionsExt::from_mode(0o600)).unwrap();
        assert_eq!(keygen(&["-y", "-f", "ours"]).trim(), Signer::read(&ours).unwrap().line());
        for comment in ["", "a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg"] {
            let name = format!("k{comment}");
            keygen(&["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", &name]);
            let line = std::fs::read_to_string(dir.path().join(format!("{name}.pub"))).unwrap();
            let read = Signer::read(&std::fs::read_to_string(dir.path().join(&name)).unwrap()).unwrap().line();
            assert_eq!(line.split(' ').take(2).collect::<Vec<_>>().join(" ").trim(), read);
        }
        for (name, kind, passphrase) in [("secret", "ed25519", "dummy passphrase"), ("ecdsa", "ecdsa", "")] {
            keygen(&["-q", "-t", kind, "-N", passphrase, "-C", "", "-f", name]);
            assert!(Signer::read(&std::fs::read_to_string(dir.path().join(name)).unwrap()).is_none());
        }
    }
}
