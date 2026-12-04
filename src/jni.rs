//! JNI plumbing: VM discovery, thread attachment, exceptions, local frames.

use ::jni::objects::{JString, JThrowable};
use ::jni::JNIEnv;
use ::jni::JavaVM;
use std::sync::OnceLock;

static VM: OnceLock<JavaVM> = OnceLock::new();

/// Returns the process JavaVM.
///
/// A failed lookup is not cached: the client library may become visible after
/// the first call, and the old C++ `pthread_once` kept returning `nullptr`
/// forever in that case.
pub fn get_vm() -> Option<&'static JavaVM> {
    if let Some(vm) = VM.get() {
        return Some(vm);
    }
    if let Some(vm) = resolve_vm() {
        // Another thread may have won the race; both wrappers point at the same
        // process VM, so returning the stored value is correct either way.
        let _ = VM.set(vm);
    }
    VM.get()
}

fn resolve_vm() -> Option<JavaVM> {
    #[cfg(target_os = "android")]
    {
        vm_from_samp()
            .or_else(vm_from_multisa)
            .or_else(vm_from_al_loader)
    }
    #[cfg(not(target_os = "android"))]
    {
        None
    }
}

#[cfg(target_os = "android")]
mod platform {
    use super::*;
    use std::ffi::{c_char, c_int, c_void};

    const RTLD_NOW: c_int = 2;
    const RTLD_NOLOAD: c_int = 4;
    const RTLD_DEFAULT: *mut c_void = std::ptr::null_mut();

    #[link(name = "dl")]
    extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    }

    type GetJniEnvFn = unsafe extern "C" fn() -> *mut ::jni::sys::JNIEnv;

    pub fn vm_from_samp() -> Option<JavaVM> {
        unsafe { vm_from_global(c"libSAMP.so", c"javaVM") }
    }

    /// Finds the VM through the 64-bit SA-MP Mobile client.
    ///
    /// The 32-bit client keeps the pointer in `libSAMP.so`'s `javaVM`; the
    /// 64-bit client (`libMultiSA.so`) uses the name `g_VM` for the same
    /// `JavaVM*` that its `JNI_OnLoad` stores.
    pub fn vm_from_multisa() -> Option<JavaVM> {
        unsafe { vm_from_global(c"libMultiSA.so", c"g_VM") }
    }

    unsafe fn vm_from_global(
        library_name: &std::ffi::CStr,
        symbol_name: &std::ffi::CStr,
    ) -> Option<JavaVM> {
        let mut library = dlopen(library_name.as_ptr(), RTLD_NOW | RTLD_NOLOAD);
        if library.is_null() {
            library = dlopen(library_name.as_ptr(), RTLD_NOW);
        }
        if library.is_null() {
            return None;
        }

        let slot = dlsym(library, symbol_name.as_ptr()).cast::<*mut ::jni::sys::JavaVM>();
        if slot.is_null() || (*slot).is_null() {
            return None;
        }
        JavaVM::from_raw(*slot).ok()
    }

    pub fn vm_from_al_loader() -> Option<JavaVM> {
        unsafe {
            let mut symbol = dlsym(RTLD_DEFAULT, c"AL_LuaGetJNIEnv".as_ptr());
            if symbol.is_null() {
                let library = dlopen(c"liballoader.so".as_ptr(), RTLD_NOW | RTLD_NOLOAD);
                if !library.is_null() {
                    symbol = dlsym(library, c"AL_LuaGetJNIEnv".as_ptr());
                }
            }
            if symbol.is_null() {
                return None;
            }

            let get_env: GetJniEnvFn = std::mem::transmute(symbol);
            let raw = get_env();
            if raw.is_null() {
                return None;
            }
            let env = JNIEnv::from_raw(raw).ok()?;
            env.get_java_vm().ok()
        }
    }
}

#[cfg(target_os = "android")]
use platform::{vm_from_al_loader, vm_from_multisa, vm_from_samp};

/// Builds the text used by every JNI error path.
pub fn format_exception(where_: &str, detail: Option<&str>) -> String {
    match detail {
        Some(detail) if !detail.is_empty() => format!("{where_}: {detail}"),
        _ => format!("{where_}: java exception"),
    }
}

/// Clears a pending Java exception and returns its text.
pub fn take_exception(env: &mut JNIEnv<'_>, where_: &str) -> Option<String> {
    if !env.exception_check().unwrap_or(false) {
        return None;
    }

    let throwable = env.exception_occurred().ok();
    let _ = env.exception_clear();
    let detail = throwable.and_then(|throwable| exception_text(env, &throwable));
    Some(format_exception(where_, detail.as_deref()))
}

fn exception_text(env: &mut JNIEnv<'_>, throwable: &JThrowable<'_>) -> Option<String> {
    let value = match env.call_method(throwable, "toString", "()Ljava/lang/String;", &[]) {
        Ok(value) => value,
        Err(_) => {
            let _ = env.exception_clear();
            return None;
        }
    };
    let object = value.l().ok()?;
    let text: JString = object.into();
    let result = env.get_string(&text);
    match result {
        Ok(text) => Some(text.into()),
        Err(_) => {
            let _ = env.exception_clear();
            None
        }
    }
}

/// Converts a `jni` result into a readable error, preserving Java exceptions.
pub fn checked<T>(
    env: &mut JNIEnv<'_>,
    where_: &str,
    result: ::jni::errors::Result<T>,
) -> Result<T, String> {
    match result {
        Ok(value) => Ok(value),
        Err(error) => match take_exception(env, where_) {
            Some(message) => Err(message),
            None => Err(format!("{where_}: {error}")),
        },
    }
}

#[derive(Debug)]
pub enum LocalFrameError {
    Java(::jni::errors::Error),
    Message(String),
}

impl From<::jni::errors::Error> for LocalFrameError {
    fn from(error: ::jni::errors::Error) -> Self {
        Self::Java(error)
    }
}

impl std::fmt::Display for LocalFrameError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Java(error) => write!(formatter, "{error}"),
            Self::Message(message) => formatter.write_str(message),
        }
    }
}

impl std::error::Error for LocalFrameError {}

/// Runs `body` inside a JNI local reference frame of `capacity` slots.
pub fn with_local_frame<T>(
    env: &mut JNIEnv<'_>,
    capacity: i32,
    body: impl FnOnce(&mut JNIEnv<'_>) -> Result<T, String>,
) -> Result<T, String> {
    env.with_local_frame(capacity, |env| body(env).map_err(LocalFrameError::Message))
        .map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::format_exception;

    #[test]
    fn formats_java_exception() {
        assert_eq!(
            format_exception("read", Some("java.io.IOException: x")),
            "read: java.io.IOException: x"
        );
    }

    #[test]
    fn formats_missing_exception() {
        assert_eq!(format_exception("read", None), "read: java exception");
        assert_eq!(format_exception("read", Some("")), "read: java exception");
    }
}
