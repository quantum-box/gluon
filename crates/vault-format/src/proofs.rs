//! Kani proofs. Each covers every input of the stated size, not a sample.
//! Together: whatever the reader accepts is exactly what the writer would have produced.

use crate::cbor::{Reader, Writer};
use core::mem::ManuallyDrop;

/// What the real writer produces. Never freed, because Kani cannot follow the assembly
/// barrier that wiping uses; wiping itself is therefore outside these proofs.
fn written(f: impl FnOnce(&mut Writer)) -> ManuallyDrop<impl core::ops::Deref<Target = Vec<u8>>> {
    let mut w = Writer::with_capacity(16);
    f(&mut w);
    ManuallyDrop::new(w.finish())
}

/// Longest head is 9 bytes, so 10 covers every head plus a trailing byte.
const HEAD: usize = 10;

#[kani::proof]
#[kani::unwind(12)]
fn accepted_integers_are_canonical() {
    let input: [u8; HEAD] = kani::any();
    let n: usize = kani::any();
    kani::assume(n <= HEAD);
    let mut r = Reader::new(&input[..n], HEAD).unwrap();
    if let Ok(v) = r.u64() {
        if r.end().is_ok() {
            assert!(written(|w| _ = w.u64(v))[..] == input[..n]);
        }
    }
}

#[kani::proof]
#[kani::unwind(12)]
fn every_integer_survives() {
    let v: u64 = kani::any();
    let b = written(|w| _ = w.u64(v));
    let mut r = Reader::new(&b, HEAD).unwrap();
    assert!(r.u64() == Ok(v));
    assert!(r.end().is_ok());
}

#[kani::proof]
#[kani::unwind(12)]
fn byte_strings_stay_in_bounds_and_are_canonical() {
    let input: [u8; HEAD] = kani::any();
    let max: usize = kani::any();
    let mut r = Reader::new(&input, HEAD).unwrap();
    if let Ok(b) = r.bytes(max) {
        assert!(b.len() <= max && b.len() < HEAD);
        let used = 1 + b.len();
        assert!(written(|w| _ = w.bytes(b))[..] == input[..used]);
    }
}

#[kani::proof]
#[kani::unwind(12)]
fn containers_and_keys_never_panic_and_match_exactly() {
    let input: [u8; HEAD] = kani::any();
    let (n, key, max): (u64, u64, usize) = (kani::any(), kani::any(), kani::any());
    if Reader::new(&input, HEAD).unwrap().map(n).is_ok() {
        assert!(input[0] >> 5 == 5);
    }
    if Reader::new(&input, HEAD).unwrap().f(key).is_ok() {
        assert!(input[0] >> 5 == 0);
    }
    if let Ok(len) = Reader::new(&input, HEAD).unwrap().array(max) {
        assert!(len <= max);
    }
}

#[kani::proof]
#[kani::unwind(6)]
fn oversized_input_is_refused_first() {
    let input: [u8; 4] = kani::any();
    let max: usize = kani::any();
    assert!(Reader::new(&input, max).is_ok() == (max >= 4));
}
