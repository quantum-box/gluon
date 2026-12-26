//! Wipes all memory the vault's code gives back.

use std::alloc::{GlobalAlloc, Layout, System};

pub struct Wiping;

// SAFETY: memory comes from and returns to `System` with the same layout. `realloc` is left to the
// default, which allocates, copies and calls `dealloc`, so a block that moves is wiped as well.
unsafe impl GlobalAlloc for Wiping {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller keeps the contract of `alloc`.
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: the caller keeps the contract of `alloc_zeroed`.
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
        // SAFETY: the caller hands over `layout.size()` bytes that nobody else uses.
        unsafe { wipe(block, layout.size()) };
        // SAFETY: allocated by `System` with this layout.
        unsafe { System.dealloc(block, layout) }
    }
}

/// Volatile, because the compiler may drop ordinary writes to memory that is about to be freed.
///
/// # Safety
/// `block` must be valid for writing `len` bytes.
unsafe fn wipe(block: *mut u8, len: usize) {
    let words = if block.addr().is_multiple_of(8) { len / 8 } else { 0 };
    for i in 0..words {
        // SAFETY: aligned, and within the first `words * 8 <= len` bytes.
        unsafe { block.cast::<u64>().add(i).write_volatile(0) };
    }
    for i in words * 8..len {
        // SAFETY: within `len` bytes.
        unsafe { block.add(i).write_volatile(0) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_byte_is_wiped_and_nothing_beside_them() {
        #[repr(align(8))]
        struct Room([u8; 48]);
        for start in 1..10 {
            for len in 0..30 {
                let mut room = Room([7; 48]);
                // SAFETY: start + len is within the room.
                unsafe { wipe(room.0.as_mut_ptr().add(start), len) };
                for (i, b) in room.0.iter().enumerate() {
                    assert_eq!(*b, if (start..start + len).contains(&i) { 0 } else { 7 });
                }
            }
        }
    }
}
