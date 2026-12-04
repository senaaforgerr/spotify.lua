//! Stable C ABI consumed by LuaJIT FFI.
//!
//! Every entry point is wrapped in [`guard`], so a Rust panic is converted into
//! the documented error value instead of unwinding into the Lua runtime.

use crate::ffi::{copy_text, cstr, guard};
use crate::{http_queue, player};
use std::ffi::{c_char, c_void};

unsafe fn text(ptr: *const c_char) -> Option<String> {
    cstr(ptr).map(|value| value.to_string_lossy().into_owned())
}

/// # Safety
///
/// `url` must be null or point to a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn sp_audio_play(url: *const c_char) -> i32 {
    guard(-1, || {
        let Some(url) = text(url) else {
            return -1;
        };
        if url.is_empty() {
            return -1;
        }
        player::audio_play(&url)
    })
}

#[no_mangle]
pub extern "C" fn sp_audio_pause() {
    guard((), player::audio_pause)
}

#[no_mangle]
pub extern "C" fn sp_audio_resume() {
    guard((), player::audio_resume)
}

#[no_mangle]
pub extern "C" fn sp_audio_stop() {
    guard((), player::audio_stop)
}

#[no_mangle]
pub extern "C" fn sp_audio_seek(ms: i32) {
    guard((), || player::audio_seek(ms))
}

#[no_mangle]
pub extern "C" fn sp_audio_set_volume(left: f32, right: f32) {
    guard((), || player::audio_set_volume(left, right))
}

#[no_mangle]
pub extern "C" fn sp_audio_state() -> i32 {
    guard(0, player::audio_state)
}

#[no_mangle]
pub extern "C" fn sp_audio_get_position_ms() -> i32 {
    guard(0, player::audio_position_ms)
}

#[no_mangle]
pub extern "C" fn sp_audio_get_duration_ms() -> i32 {
    guard(0, player::audio_duration_ms)
}

/// # Safety
///
/// `out` must be null or point to a writable buffer of `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn sp_audio_error(out: *mut c_char, capacity: i32) -> i32 {
    guard(0, || {
        if out.is_null() || capacity <= 0 {
            return 0;
        }
        let mut buffer = [0u8; 512];
        let found = player::audio_error(&mut buffer);
        if found != 0 {
            let message = std::ffi::CStr::from_bytes_until_nul(&buffer)
                .map(|value| value.to_string_lossy())
                .unwrap_or_default();
            copy_text(out, capacity, &message);
        }
        found
    })
}

/// # Safety
///
/// String pointers must be null or valid NUL-terminated strings. When
/// `length` is positive, `body` must point to at least `length` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn sp_http_request(
    method: *const c_char,
    url: *const c_char,
    headers: *const c_char,
    body: *const c_char,
    length: i32,
) -> i32 {
    guard(-1, || {
        if length < 0 || length > http_queue::MAX_POST as i32 {
            return -1;
        }
        if length > 0 && body.is_null() {
            return -1;
        }
        let Some(url) = text(url) else {
            return -1;
        };
        if url.is_empty() {
            return -1;
        }
        let method = text(method).unwrap_or_else(|| "GET".to_owned());
        let headers = text(headers).unwrap_or_default();
        let body = if length > 0 {
            std::slice::from_raw_parts(body.cast::<u8>(), length as usize)
        } else {
            &[]
        };
        http_queue::enqueue(&method, &url, &headers, body)
    })
}

/// # Safety
///
/// String pointers must be null or valid NUL-terminated strings.
#[no_mangle]
pub unsafe extern "C" fn sp_http_get(url: *const c_char, headers: *const c_char) -> i32 {
    guard(-1, || {
        let Some(url) = text(url) else {
            return -1;
        };
        if url.is_empty() {
            return -1;
        }
        let headers = text(headers).unwrap_or_default();
        http_queue::enqueue("GET", &url, &headers, &[])
    })
}

#[no_mangle]
pub extern "C" fn sp_http_state(id: i32) -> i32 {
    guard(-1, || http_queue::http_state(id))
}

#[no_mangle]
pub extern "C" fn sp_http_status(id: i32) -> i32 {
    guard(-1, || http_queue::http_status(id))
}

#[no_mangle]
pub extern "C" fn sp_http_size(id: i32) -> i32 {
    guard(-1, || http_queue::http_size(id))
}

/// # Safety
///
/// `out` must be null or point to a writable buffer of `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn sp_http_read(id: i32, out: *mut c_void, capacity: i32) -> i32 {
    guard(-1, || {
        if out.is_null() || capacity <= 0 {
            return -1;
        }
        // The caller guarantees a writable buffer of `capacity` bytes, the same
        // contract as the old C++ export.
        http_queue::http_read(id, out.cast::<u8>(), capacity as usize)
    })
}

/// # Safety
///
/// `out` must be null or point to a writable buffer of `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn sp_http_error(id: i32, out: *mut c_char, capacity: i32) -> i32 {
    guard(0, || {
        if out.is_null() || capacity <= 0 {
            return 0;
        }
        let mut buffer = [0u8; 512];
        let found = http_queue::http_error(id, &mut buffer);
        if found != 0 {
            let message = std::ffi::CStr::from_bytes_until_nul(&buffer)
                .map(|value| value.to_string_lossy())
                .unwrap_or_default();
            copy_text(out, capacity, &message);
        }
        found
    })
}

#[no_mangle]
pub extern "C" fn sp_http_release(id: i32) -> i32 {
    guard(-1, || http_queue::http_release(id))
}

/// Opens `url` with an Android `ACTION_VIEW` intent.
///
/// Returns `0` on success, `-1` for an invalid URL, `-2` when no JavaVM is
/// available, and `-3` when the intent could not be started.
///
/// # Safety
///
/// `url` must be null or point to a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn sp_open_url(url: *const c_char) -> i32 {
    guard(-1, || {
        let Some(url) = text(url) else {
            return -1;
        };
        if url.is_empty() {
            return -1;
        }
        let Some(vm) = crate::jni::get_vm() else {
            return -2;
        };
        match crate::intent::open_url(vm, &url) {
            Ok(()) => 0,
            Err(error) => {
                crate::log::error(&format!("open url failed: {error}"));
                -3
            }
        }
    })
}

/// Stops HTTP workers during script termination. Not part of the original C++
/// library, but `spotify.lua` already calls it when present.
#[no_mangle]
pub extern "C" fn sp_http_shutdown() {
    guard((), http_queue::shutdown)
}
