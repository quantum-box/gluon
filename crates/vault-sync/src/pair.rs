//! Adding a device. The device that manages the list shows a code; the new one reads it with its camera.
//!
//! The code carries a secret, so the server that passes the two letters on learns and changes nothing. It also
//! commits to a number that stays hidden until the new device has sent its keys. The six digits on both screens
//! come from that number and those keys. So even someone who took a picture of the code, and answers first or
//! stands between the two, cannot try out keys until the digits match: they have one guess in a million.

use crate::*;
use vault_crypto::{Key, PairSeal, PairSecret, Usage, random};
use vault_format::{Sealed, cbor::Reader};

const CODE: usize = 1 + 32 + 32;
const REQUEST: &[u8] = b"gluon-sync-request";

fn sealing_key(secret: &Key<PairSecret>, letter: &str) -> Key<PairSeal> {
    let mut w = Writer::default();
    w.array(5).text("gluon-sync-pair").u64(FORMAT).u64(SUITE).text(PairSeal::DERIVE).text(letter);
    secret.derive(&w.finish())
}

fn seal(rng: &dyn Entropy, secret: &Key<PairSecret>, letter: &str, plain: &[u8]) -> Result<Vec<u8>> {
    let s = sealing_key(secret, letter).seal(rng, b"", plain).map_err(SyncError::Vault)?;
    let mut w = Writer::default();
    w.array(5).u64(FORMAT).u64(SUITE).bytes(&s.nonce).bytes(&s.commitment).bytes(&s.ciphertext);
    Ok(w.finish_public())
}

fn open(secret: &Key<PairSecret>, letter: &str, bytes: &[u8]) -> Result<Zeroizing<Vec<u8>>, VaultError> {
    let mut r = Reader::new(bytes, 16 * 1024)?;
    let fields = r.array(usize::MAX)?;
    if r.u64()? != FORMAT || r.u64()? != SUITE {
        return Err(VaultError::UnsupportedFormat);
    }
    let s = Sealed { nonce: r.fixed()?, commitment: r.fixed()?, ciphertext: r.bytes(16 * 1024)?.to_vec() };
    r.end()?;
    if fields != 5 {
        return Err(VaultError::IntegrityFailure);
    }
    sealing_key(secret, letter).open(b"", &s)
}

/// Who is meant to read the code. A device of the same owner gets the whole vault, another person only what is
/// shared with them. Neither code can be taken for the other: it says which it is, and so does its commitment.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Guest {
    Device,
    Person,
}

impl Guest {
    fn first_byte(self) -> u8 {
        match self {
            Self::Device => FORMAT as u8,
            Self::Person => 0x80 | FORMAT as u8,
        }
    }
    fn label(self) -> &'static str {
        match self {
            Self::Device => "gluon-sync-pair-commitment",
            Self::Person => "gluon-share-pair-commitment",
        }
    }
}

/// What the new device may trust from then on: the group, and its list of devices when the code was made.
fn commitment(guest: Guest, number: &[u8; 32], group: &Digest, anchor: &Digest) -> Digest {
    hash(guest.label(), &[number, &group.0, &anchor.0])
}

/// Six digits, the same on both screens if nobody is in between.
fn digits(request: &[u8], number: &[u8; 32]) -> String {
    let h = hash("gluon-sync-pair-digits", &[request, number]).0;
    let n = h[..8].iter().fold(0u64, |a, b| a << 8 | u64::from(*b));
    format!("{:06}", n % 1_000_000)
}

/// Where the two letters wait for each other: names that only someone with the code can know. The server that
/// keeps letters for a few minutes for a phone (`relay/`) does the same for these.
pub struct Places {
    pub request: String,
    pub reply: String,
}

fn places(secret: &Key<PairSecret>) -> Places {
    let name = |letter: &str| {
        let h = hash("gluon-sync-pair-place", &[&*secret.expose(), letter.as_bytes()]);
        h.0[..16].iter().map(|b| format!("{b:02x}")).collect()
    };
    Places { request: name("request"), reply: name("reply") }
}

/// Held by the device that manages the list, while its code is on the screen.
pub struct Invitation {
    guest: Guest,
    secret: Key<PairSecret>,
    number: [u8; 32],
    group: Digest,
    anchor: Digest,
}

/// Someone answered the code. They count for nothing until the owner has compared the digits and passed them
/// to `Replica::change`.
pub struct Applicant {
    pub keys: PublicKeys,
    pub digits: String,
}

impl Invitation {
    pub(crate) fn new(rng: &dyn Entropy, guest: Guest, group: Digest, anchor: Digest) -> Result<Self> {
        let made = || Ok(Self { guest, secret: Key::generate(rng)?, number: random(rng)?, group, anchor });
        made().map_err(SyncError::Vault)
    }

    #[cfg(test)]
    pub(crate) fn with_secret_of(self, other: &Self) -> Self {
        Self { secret: Key::from_bytes(&*other.secret.expose()).unwrap(), ..self }
    }

    /// For the screen only. Must not be stored or sent.
    pub fn code(&self) -> Zeroizing<Vec<u8>> {
        Zeroizing::new([&[self.guest.first_byte()][..], &*self.secret.expose(), &commitment(self.guest, &self.number, &self.group, &self.anchor).0].concat())
    }

    pub fn places(&self) -> Places {
        places(&self.secret)
    }

    /// Takes one answer and gives the letter to send back. The code is used up, even if the answer was wrong:
    /// a second one could be made to fit the number that is now known.
    pub fn answer(self, rng: &dyn Entropy, request: &[u8]) -> Result<(Applicant, Vec<u8>)> {
        let plain = open(&self.secret, "request", request).map_err(refused)?;
        let read = || {
            let mut r = Reader::new(&plain, 16 * 1024)?;
            if r.array(2)? != 2 {
                return Err(VaultError::IntegrityFailure);
            }
            let (body, signature) = (r.bytes(16 * 1024)?, r.bytes(SIGNATURE)?);
            r.end()?;
            let mut r = Reader::new(body, 16 * 1024)?;
            let keys = PublicKeys::read(&mut r)?;
            r.end()?;
            // They hold the key. That it is the right device, only the digits show.
            keys.sign.verify(REQUEST, body, signature)?;
            Ok(keys)
        };
        let keys = read().map_err(refused)?;
        let mut w = Writer::default();
        w.array(3).bytes(&self.number).bytes(&self.group.0).bytes(&self.anchor.0);
        let letter = seal(rng, &self.secret, "reply", &w.finish())?;
        Ok((Applicant { keys, digits: digits(&plain, &self.number) }, letter))
    }
}

/// Held by the new device, from reading the code until the reply.
pub struct Joining {
    guest: Guest,
    device: Device,
    secret: Key<PairSecret>,
    commitment: Digest,
    request: Zeroizing<Vec<u8>>,
}

impl Joining {
    /// Makes the keys of this device, and the letter to send.
    pub fn begin(rng: &dyn Entropy, code: &[u8]) -> Result<(Self, Vec<u8>)> {
        Self::read(rng, Guest::Device, code, || Device::generate(rng))
    }

    /// Answers the code of another person, with the keys that this device has already.
    pub fn begin_as(rng: &dyn Entropy, device: &Device, code: &[u8]) -> Result<(Self, Vec<u8>)> {
        Self::read(rng, Guest::Person, code, || device.again())
    }

    fn read(rng: &dyn Entropy, guest: Guest, code: &[u8], device: impl FnOnce() -> Result<Device>) -> Result<(Self, Vec<u8>)> {
        let other = match guest {
            Guest::Device => Guest::Person,
            Guest::Person => Guest::Device,
        };
        match code.first() {
            Some(f) if *f == guest.first_byte() && code.len() == CODE => {}
            Some(f) if *f != guest.first_byte() && *f != other.first_byte() => return Err(SyncError::Unsupported),
            _ => return Err(SyncError::Refused),
        }
        let secret = Key::from_bytes(&code[1..33]).map_err(refused)?;
        let commitment = Digest(code[33..].try_into().map_err(|_| SyncError::Refused)?);
        let device = device()?;
        let mut w = Writer::default();
        device.keys.write(&mut w);
        let body = w.finish();
        let signature = device.sign.sign(REQUEST, &body).map_err(SyncError::Vault)?;
        let mut w = Writer::default();
        w.array(2).bytes(&body).bytes(&signature);
        let request = w.finish();
        let letter = seal(rng, &secret, "request", &request)?;
        Ok((Self { guest, device, secret, commitment, request }, letter))
    }

    pub fn places(&self) -> Places {
        places(&self.secret)
    }

    /// The replica opens nothing until it has been given the list that the code vouched for.
    pub fn finish(self, reply: &[u8]) -> Result<(Replica, String)> {
        let plain = open(&self.secret, "reply", reply).map_err(refused)?;
        let read = || {
            let mut r = Reader::new(&plain, 1024)?;
            if r.array(3)? != 3 {
                return Err(VaultError::IntegrityFailure);
            }
            let found = (r.fixed()?, Digest(r.fixed()?), Digest(r.fixed()?));
            r.end()?;
            Ok(found)
        };
        let (number, group, anchor) = read().map_err(refused)?;
        if commitment(self.guest, &number, &group, &anchor) != self.commitment {
            return Err(SyncError::Refused);
        }
        Ok((Replica::empty(self.device, group, anchor), digits(&self.request, &number)))
    }
}
