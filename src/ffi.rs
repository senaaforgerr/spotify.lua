//! Small helpers shared by the C exports.

use std::any::Any;
use std::ffi::{c_char, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};

/// Runs `body`, turning a panic into `fallback` and a log line.
///
/// Every `extern "C"` entry point goes through this function. A panic must
/// never unwind into LuaJIT or the Android runtime.
pub fn guard<T>(fallback: T, body: impl FnOnce() -> T) -> T {
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(value) => value,
        Err(payload) => {
            crate::log::error(&format!(
                "panic in native call: {}",
                panic_message(payload.as_ref())
            ));
            fallback
        }
    }
}

pub(crate) fn panic_message(payload: &(dyn Any + Send)) -> String {
    if let Some(text) = payload.downcast_ref::<&str>() {
        (*text).to_owned()
    } else if let Some(text) = payload.downcast_ref::<String>() {
        text.clone()
    } else {
        "unknown panic".to_owned()
    }
}

/// Reads a NUL-terminated C string.
///
/// # Safety
///
/// `ptr` must be null or point to a valid NUL-terminated string for the
/// duration of the returned borrow.
pub unsafe fn cstr<'a>(ptr: *const c_char) -> Option<&'a CStr> {
    if ptr.is_null() {
        None
    } else {
        Some(CStr::from_ptr(ptr))
    }
}

/// Copies `text` into a caller-provided buffer and always NUL-terminates it.
///
/// The copy is truncated to `capacity - 1` bytes on a UTF-8 character
/// boundary and stops at the first interior NUL, matching the old C++
/// `snprintf("%s")` behavior.
///
/// # Safety
///
/// `out` must be null or point to a writable buffer of at least `capacity`
/// bytes.
pub unsafe fn copy_text(out: *mut c_char, capacity: i32, text: &str) {
    if out.is_null() || capacity <= 0 {
        return;
    }

    let length = text_length(text, capacity as usize);
    if length > 0 {
        std::ptr::copy_nonoverlapping(text.as_bytes().as_ptr(), out.cast::<u8>(), length);
    }
    *out.add(length) = 0;
}

/// Safe variant for buffers that are already initialized.
pub fn copy_text_slice(out: &mut [u8], text: &str) {
    if out.is_empty() {
        return;
    }
    let length = text_length(text, out.len());
    out[..length].copy_from_slice(&text.as_bytes()[..length]);
    out[length] = 0;
}

fn text_length(text: &str, capacity: usize) -> usize {
    let bytes = text.as_bytes();
    let mut length = bytes
        .iter()
        .position(|&byte| byte == 0)
        .unwrap_or(bytes.len());
    if length >= capacity {
        length = capacity - 1;
    }
    while length > 0 && !text.is_char_boundary(length) {
        length -= 1;
    }
    length
}

#[cfg(test)]
mod tests {
    use super::copy_text;
    use std::ffi::{c_char, CStr};

    fn copy(capacity: usize, text: &str) -> Vec<u8> {
        let mut buffer = vec![0x7fu8; capacity + 1];
        unsafe {
            copy_text(buffer.as_mut_ptr().cast::<c_char>(), capacity as i32, text);
        }
        buffer
    }

    #[test]
    fn copies_and_terminates() {
        let buffer = copy(8, "hello");
        assert_eq!(&buffer[..6], b"hello\0");
    }

    #[test]
    fn truncates_to_capacity() {
        let buffer = copy(4, "abcdef");
        assert_eq!(&buffer[..4], b"abc\0");
    }

    #[test]
    fn stops_at_interior_nul() {
        let buffer = copy(16, "ab\0cd");
        let text = unsafe { CStr::from_ptr(buffer.as_ptr().cast::<c_char>()) };
        assert_eq!(text.to_str().unwrap(), "ab");
    }

    #[test]
    fn keeps_utf8_boundary() {
        let buffer = copy(3, "éé");
        let text = unsafe { CStr::from_ptr(buffer.as_ptr().cast::<c_char>()) };
        assert_eq!(text.to_str().unwrap(), "é");
    }

    #[test]
    fn ignores_null_or_empty_buffer() {
        unsafe {
            copy_text(std::ptr::null_mut(), 8, "ignored");
            copy_text(std::ptr::null_mut(), 0, "ignored");
        }
    }
}
