//! Minimal logging that works both on Android and on the host.

const TAG: &str = "spaudio";

#[cfg(target_os = "android")]
mod platform {
    use std::ffi::{c_char, c_int, CString};

    pub const ANDROID_LOG_INFO: c_int = 4;
    pub const ANDROID_LOG_ERROR: c_int = 6;
    pub const ANDROID_LOG_WARN: c_int = 5;

    #[link(name = "log")]
    extern "C" {
        pub fn __android_log_write(prio: c_int, tag: *const c_char, text: *const c_char) -> c_int;
    }

    pub fn write(prio: c_int, tag: &str, message: &str) {
        let tag = CString::new(tag).unwrap_or_default();
        let message = CString::new(message).unwrap_or_default();
        // The return value is only the number of bytes written.
        unsafe {
            __android_log_write(prio, tag.as_ptr(), message.as_ptr());
        }
    }
}

fn clean(message: &str) -> &str {
    match message.find('\0') {
        Some(index) => &message[..index],
        None => message,
    }
}

pub fn info(message: &str) {
    let message = clean(message);
    #[cfg(target_os = "android")]
    platform::write(platform::ANDROID_LOG_INFO, TAG, message);
    #[cfg(not(target_os = "android"))]
    eprintln!("[{TAG}] {message}");
}

pub fn error(message: &str) {
    let message = clean(message);
    #[cfg(target_os = "android")]
    platform::write(platform::ANDROID_LOG_ERROR, TAG, message);
    #[cfg(not(target_os = "android"))]
    eprintln!("[{TAG}] {message}");
}

pub fn warn(message: &str) {
    let message = clean(message);
    #[cfg(target_os = "android")]
    platform::write(platform::ANDROID_LOG_WARN, TAG, message);
    #[cfg(not(target_os = "android"))]
    eprintln!("[{TAG}] warning: {message}");
}

#[cfg(test)]
mod tests {
    use super::clean;

    #[test]
    fn stops_at_nul() {
        assert_eq!(clean("before\0after"), "before");
        assert_eq!(clean("plain"), "plain");
    }
}
