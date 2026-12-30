//! Turns pointers into slices and back. Every decision is made in vault-service.

use std::ptr::{null_mut, slice_from_raw_parts_mut};
use std::sync::LazyLock;
use vault_service::{Code, MESSAGE_MAX, Service};
use zeroize::{Zeroize, Zeroizing};

#[cfg(target_os = "android")]
mod android;
mod wipe;

/// Copies of secrets end up in places we do not control, such as inside the password checker.
#[global_allocator]
static MEMORY: wipe::Wiping = wipe::Wiping;

static SERVICE: LazyLock<Service> = LazyLock::new(Service::default);

#[repr(C)]
pub struct GlBuf {
    ptr: *mut u8,
    len: usize,
}

impl GlBuf {
    const EMPTY: Self = Self { ptr: null_mut(), len: 0 };
}

/// # Safety
/// `request` must be null or point to `request_len` readable bytes that nobody changes during the
/// call. `out` must be null or point to writable space for one `GlBuf`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gl_call(handle: u64, op: u32, request: *const u8, request_len: usize, out: *mut GlBuf) -> i32 {
    if out.is_null() {
        return Code::BadRequest as i32;
    }
    // SAFETY: not null, and the caller promises room for one GlBuf. It may hold anything until now.
    unsafe { out.write(GlBuf::EMPTY) };
    if request.is_null() || request_len > MESSAGE_MAX {
        return Code::BadRequest as i32;
    }
    // Copied first, so nothing that changes the caller's memory can change a checked request.
    // SAFETY: not null, bounded, and the caller promises `request_len` readable bytes.
    let request = Zeroizing::new(unsafe { std::slice::from_raw_parts(request, request_len) }.to_vec());
    match SERVICE.call(handle, op, &request) {
        Ok(reply) => {
            // An exact copy: the reply's spare room is wiped with it, not handed over.
            let copy: Box<[u8]> = reply.as_slice().into();
            let len = copy.len();
            // SAFETY: as above.
            unsafe { out.write(GlBuf { ptr: Box::into_raw(copy).cast(), len }) };
            0
        }
        Err(code) => code as i32,
    }
}

/// # Safety
/// `buf` must come from `gl_call` and must not have been freed before.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gl_buf_free(buf: GlBuf) {
    if !buf.ptr.is_null() {
        // SAFETY: the caller promises this is an unfreed reply, which was made by Box::into_raw.
        let mut b = unsafe { Box::from_raw(slice_from_raw_parts_mut(buf.ptr, buf.len)) };
        b.zeroize();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(handle: u64, op: u32, request: Option<&[u8]>) -> (i32, GlBuf) {
        let mut out = GlBuf { ptr: 8 as *mut u8, len: 99 };
        let (p, n) = request.map_or((std::ptr::null(), 0), |r| (r.as_ptr(), r.len()));
        // SAFETY: a live slice or null, and a live GlBuf.
        (unsafe { gl_call(handle, op, p, n, &mut out) }, out)
    }

    #[test]
    fn bad_pointers_and_sizes_are_refused_and_leave_nothing_to_free() {
        let big = vec![0; MESSAGE_MAX + 1];
        for (code, out) in [call(0, 24, None), call(0, 24, Some(&big)), call(0, 24, Some(&[])), call(0, 99, Some(&[0x80])), call(7, 5, Some(&[0x80]))] {
            assert!(code > 0 && out.ptr.is_null() && out.len == 0);
        }
        // SAFETY: null is allowed.
        assert_eq!(unsafe { gl_call(0, 24, [0x80].as_ptr(), 1, null_mut()) }, Code::BadRequest as i32);
        // SAFETY: an empty buffer owns nothing.
        unsafe { gl_buf_free(GlBuf::EMPTY) };
    }

    /// `[folder, ""]`: no keychain access group.
    #[test]
    fn only_a_library_for_tests_can_open_without_the_keychain() {
        let folder = std::env::temp_dir().join("gluon-nothing-here");
        let folder = folder.to_str().unwrap().as_bytes();
        let request = [&[0x82, 0x78, u8::try_from(folder.len()).unwrap()], folder, &[0x60]].concat();
        let (code, out) = call(0, 1, Some(&request));
        assert_eq!(code, if cfg!(feature = "file-notes") { 0 } else { Code::BadRequest as i32 });
        // SAFETY: a live reply or an empty one, freed once.
        unsafe { gl_buf_free(out) };
    }

    #[test]
    fn a_reply_is_handed_over_whole() {
        let (code, out) = call(0, 24, Some(&[0x80]));
        assert_eq!(code, 0);
        // SAFETY: a live reply, read before it is freed exactly once.
        let text = unsafe { std::slice::from_raw_parts(out.ptr, out.len) }.to_vec();
        unsafe { gl_buf_free(out) };
        // Six short texts, each after its length, and nothing behind them.
        let end = (0..6).fold(1, |at, _| at + 1 + usize::from(text[at] - 0x60));
        assert!(text[0] == 0x86 && end == text.len());
    }
}
