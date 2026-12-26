//! The strict CBOR subset used by every envelope (RFC 8949 section 4.2.1).
//! One value has exactly one encoding; anything else is rejected, not normalised.

use vault_types::{Result, VaultError};
use zeroize::Zeroizing;

const BAD: VaultError = VaultError::IntegrityFailure;

/// The buffer is wiped on drop because it may hold a plaintext payload.
#[derive(Default)]
pub struct Writer(Zeroizing<Vec<u8>>);

impl Writer {
    pub fn with_capacity(n: usize) -> Self {
        Self(Zeroizing::new(Vec::with_capacity(n)))
    }

    fn head(&mut self, major: u8, n: u64) -> &mut Self {
        let m = major << 5;
        match n {
            0..=23 => self.0.push(m | n as u8),
            24..=0xff => self.0.extend([m | 24, n as u8]),
            0x100..=0xffff => {
                self.0.push(m | 25);
                self.0.extend((n as u16).to_be_bytes());
            }
            0x1_0000..=0xffff_ffff => {
                self.0.push(m | 26);
                self.0.extend((n as u32).to_be_bytes());
            }
            _ => {
                self.0.push(m | 27);
                self.0.extend(n.to_be_bytes());
            }
        }
        self
    }

    pub fn map(&mut self, n: u64) -> &mut Self {
        self.head(5, n)
    }
    pub fn array(&mut self, n: usize) -> &mut Self {
        self.head(4, n as u64)
    }
    /// Map key. Schemas number their fields 0, 1, 2, ... in order.
    pub fn f(&mut self, key: u64) -> &mut Self {
        self.head(0, key)
    }
    pub fn u64(&mut self, n: u64) -> &mut Self {
        self.head(0, n)
    }
    pub fn bytes(&mut self, b: &[u8]) -> &mut Self {
        self.head(2, b.len() as u64);
        self.0.extend_from_slice(b);
        self
    }
    pub fn text(&mut self, s: &str) -> &mut Self {
        self.head(3, s.len() as u64);
        self.0.extend_from_slice(s.as_bytes());
        self
    }
    pub fn finish(self) -> Zeroizing<Vec<u8>> {
        self.0
    }
    /// For envelopes and contexts, which hold no plaintext.
    pub fn finish_public(mut self) -> Vec<u8> {
        std::mem::take(&mut *self.0)
    }
}

pub struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    pub fn new(input: &'a [u8], max: usize) -> Result<Self> {
        if input.len() > max {
            return Err(VaultError::ResourceLimit);
        }
        Ok(Self(input))
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let (a, b) = self.0.split_at_checked(n).ok_or(BAD)?;
        self.0 = b;
        Ok(a)
    }

    fn head(&mut self, major: u8) -> Result<u64> {
        let first = self.take(1)?[0];
        if first >> 5 != major {
            return Err(BAD);
        }
        let (width, min) = match first & 31 {
            n @ 0..=23 => return Ok(n.into()),
            24 => (1, 24),
            25 => (2, 0x100),
            26 => (4, 0x1_0000),
            27 => (8, 0x1_0000_0000),
            _ => return Err(BAD), // indefinite length and reserved values
        };
        let n = self.take(width)?.iter().fold(0u64, |a, b| a << 8 | u64::from(*b));
        if n < min { Err(BAD) } else { Ok(n) }
    }

    fn len(&mut self, major: u8, max: usize) -> Result<usize> {
        let n = usize::try_from(self.head(major)?).map_err(|_| BAD)?;
        if n > max { Err(VaultError::ResourceLimit) } else { Ok(n) }
    }

    pub fn map(&mut self, n: u64) -> Result<()> {
        if self.head(5)? == n { Ok(()) } else { Err(BAD) }
    }
    /// For the one place where the number of fields depends on a type inside the map.
    pub fn map_len(&mut self, max: usize) -> Result<usize> {
        self.len(5, max)
    }
    /// Demands the exact next key, so duplicates, gaps, reordering and unknown fields all fail.
    pub fn f(&mut self, key: u64) -> Result<&mut Self> {
        if self.head(0)? == key { Ok(self) } else { Err(BAD) }
    }
    pub fn array(&mut self, max: usize) -> Result<usize> {
        self.len(4, max)
    }
    pub fn u64(&mut self) -> Result<u64> {
        self.head(0)
    }
    pub fn bytes(&mut self, max: usize) -> Result<&'a [u8]> {
        let n = self.len(2, max)?;
        self.take(n)
    }
    pub fn fixed<const N: usize>(&mut self) -> Result<[u8; N]> {
        self.bytes(N)?.try_into().map_err(|_| BAD)
    }
    pub fn text(&mut self, max: usize) -> Result<&'a str> {
        let n = self.len(3, max)?;
        core::str::from_utf8(self.take(n)?).map_err(|_| BAD)
    }
    pub fn end(self) -> Result<()> {
        if self.0.is_empty() { Ok(()) } else { Err(BAD) }
    }
}
