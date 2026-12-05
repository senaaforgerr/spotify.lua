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
        platform::resolve_vm()
    }
    #[cfg(not(target_os = "android"))]
    {
        None
    }
}

#[cfg(target_os = "android")]
mod platform {
    use super::*;
    use crate::log;
    use std::ffi::{c_char, c_int, c_void, CStr, CString};

    const RTLD_NOW: c_int = 2;
    const RTLD_NOLOAD: c_int = 4;
    const RTLD_DEFAULT: *mut c_void = std::ptr::null_mut();
    const JNI_OK: c_int = 0;

    #[link(name = "dl")]
    extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        fn dlclose(handle: *mut c_void) -> c_int;
        fn dlerror() -> *const c_char;
    }

    extern "C" {
        fn __system_property_get(name: *const c_char, value: *mut c_char) -> c_int;
    }

    type GetJniEnvFn = unsafe extern "C" fn() -> *mut ::jni::sys::JNIEnv;
    type GetJavaVmFn = unsafe extern "C" fn() -> *mut ::jni::sys::JavaVM;
    type GetCreatedJavaVmsFn =
        unsafe extern "C" fn(*mut *mut ::jni::sys::JavaVM, i32, *mut i32) -> i32;
    type VmResolver = fn() -> Result<JavaVM, String>;

    static FAILURES_REPORTED: OnceLock<()> = OnceLock::new();
    static SUCCESS_REPORTED: OnceLock<()> = OnceLock::new();
    static MISSING_REPORTED: OnceLock<()> = OnceLock::new();

    pub(super) fn resolve_vm() -> Option<JavaVM> {
        let candidates: [(&str, VmResolver); 5] = [
            ("libSAMP.so:javaVM", vm_from_samp),
            ("libGTASA.so:GetJavaVM", vm_from_gtasa),
            ("libMultiSA.so:g_VM", vm_from_multisa),
            ("AL_LuaGetJNIEnv", vm_from_al_loader),
            (
                "libnativehelper.so:JNI_GetCreatedJavaVMs",
                vm_from_nativehelper,
            ),
        ];

        let mut failures = Vec::new();
        for (name, candidate) in candidates {
            match candidate() {
                Ok(vm) => {
                    report_failures(&failures);
                    report_success(name, !failures.is_empty());
                    return Some(vm);
                }
                Err(reason) => failures.push(format!("{name}: {reason}")),
            }
        }

        report_failures(&failures);
        if MISSING_REPORTED.set(()).is_ok() {
            log::error(&format!(
                "vm: no JavaVM found ({}, {}); HTTP and audio calls return -3 (see the lines above)",
                android_version(),
                bitness()
            ));
        }
        None
    }

    fn report_failures(failures: &[String]) {
        if failures.is_empty() || FAILURES_REPORTED.set(()).is_err() {
            return;
        }
        for failure in failures {
            log::warn(&format!("vm: {failure}"));
        }
    }

    fn report_success(method: &str, fallback: bool) {
        if SUCCESS_REPORTED.set(()).is_err() {
            return;
        }
        let message = format!(
            "vm: resolved via {method} ({}, {})",
            android_version(),
            bitness()
        );
        if fallback {
            log::warn(&message);
        } else {
            log::info(&message);
        }
    }

    fn bitness() -> String {
        format!("{}-bit", std::mem::size_of::<usize>() * 8)
    }

    fn android_version() -> String {
        let mut value = [0 as c_char; 92];
        let length =
            unsafe { __system_property_get(c"ro.build.version.sdk".as_ptr(), value.as_mut_ptr()) };
        if length <= 0 {
            return "Android API unknown".to_owned();
        }
        let level = unsafe { CStr::from_ptr(value.as_ptr()) }.to_string_lossy();
        if level.is_empty() {
            "Android API unknown".to_owned()
        } else {
            format!("Android API {level}")
        }
    }

    fn vm_from_samp() -> Result<JavaVM, String> {
        vm_from_any(&[c"libSAMP.so", c"libsamp.so"], c"javaVM")
    }

    /// Uses the getter exported by the game library.
    ///
    /// `libGTASA.so` receives the `JavaVM*` in its own `JNI_OnLoad` and keeps
    /// it in a global; `GetJavaVM` returns that pointer. The game library is
    /// loaded by the JVM for every process, so this path does not depend on
    /// the client library or on `libnativehelper` being initialized.
    fn vm_from_gtasa() -> Result<JavaVM, String> {
        unsafe {
            let library = loaded_library(c"libGTASA.so")?;
            let symbol = dlsym(library, c"GetJavaVM".as_ptr());
            if symbol.is_null() {
                let error = dl_error();
                dlclose(library);
                return Err(format!("libGTASA.so: GetJavaVM is not exported ({error})"));
            }

            let get_vm: GetJavaVmFn = std::mem::transmute(symbol);
            let raw = get_vm();
            dlclose(library);
            if raw.is_null() {
                return Err("libGTASA.so: GetJavaVM returned null".to_owned());
            }
            JavaVM::from_raw(raw).map_err(|error| format!("libGTASA.so: invalid JavaVM ({error})"))
        }
    }

    /// Finds the VM through the 64-bit SA-MP Mobile client.
    ///
    /// The 32-bit client keeps the pointer in `libSAMP.so`'s `javaVM`; the
    /// 64-bit client (`libMultiSA.so`) uses the name `g_VM` for the same
    /// `JavaVM*` that its `JNI_OnLoad` stores.
    fn vm_from_multisa() -> Result<JavaVM, String> {
        vm_from_any(&[c"libMultiSA.so", c"libmultisa.so"], c"g_VM")
    }

    fn vm_from_any(library_names: &[&CStr], symbol_name: &CStr) -> Result<JavaVM, String> {
        let mut reasons = Vec::new();
        for library_name in library_names {
            match unsafe { vm_from_global(library_name, symbol_name) } {
                Ok(vm) => return Ok(vm),
                Err(reason) => reasons.push(reason),
            }
        }
        Err(reasons.join("; "))
    }

    /// Returns a handle to an already-loaded library without loading a second
    /// copy.
    ///
    /// `JNI_OnLoad` is only called by `System.loadLibrary`, never by `dlopen`,
    /// so a freshly loaded copy cannot provide a `JavaVM`. The old fallback
    /// loaded one anyway, which only added a second copy to the process.
    unsafe fn loaded_library(library_name: &CStr) -> Result<*mut c_void, String> {
        let mut library = dlopen(library_name.as_ptr(), RTLD_NOW | RTLD_NOLOAD);
        if library.is_null() {
            let error = dl_error();
            let mapped = mapped_path(library_name);
            if let Some(path) = mapped.as_deref().filter(|path| !path.contains('!')) {
                if let Ok(path) = CString::new(path) {
                    library = dlopen(path.as_ptr(), RTLD_NOW | RTLD_NOLOAD);
                }
            }
            if library.is_null() {
                return Err(match mapped {
                    Some(path) => format!(
                        "{} is not visible to dlopen ({error}); mapped as {path}",
                        library_name.to_string_lossy()
                    ),
                    None => format!("{} is not loaded ({error})", library_name.to_string_lossy()),
                });
            }
        }
        Ok(library)
    }

    unsafe fn vm_from_global(library_name: &CStr, symbol_name: &CStr) -> Result<JavaVM, String> {
        let library = loaded_library(library_name)?;
        let slot = dlsym(library, symbol_name.as_ptr()).cast::<*mut ::jni::sys::JavaVM>();
        if slot.is_null() {
            let error = dl_error();
            dlclose(library);
            return Err(format!(
                "{}: {} is not exported ({error})",
                library_name.to_string_lossy(),
                symbol_name.to_string_lossy()
            ));
        }
        let raw = *slot;
        if raw.is_null() {
            dlclose(library);
            return Err(format!(
                "{}: {} is null (JNI_OnLoad was not called)",
                library_name.to_string_lossy(),
                symbol_name.to_string_lossy()
            ));
        }
        let vm = JavaVM::from_raw(raw).map_err(|error| {
            format!(
                "{}: invalid JavaVM ({error})",
                library_name.to_string_lossy()
            )
        });
        dlclose(library);
        vm
    }

    fn mapped_path(library_name: &CStr) -> Option<String> {
        let name = library_name.to_str().ok()?;
        let maps = std::fs::read_to_string("/proc/self/maps").ok()?;
        for line in maps.lines() {
            let Some(path) = line.split_whitespace().last() else {
                continue;
            };
            let path = path.strip_suffix(" (deleted)").unwrap_or(path);
            if path.rsplit('/').next() == Some(name) {
                return Some(path.to_owned());
            }
        }
        None
    }

    fn dl_error() -> String {
        let error = unsafe { dlerror() };
        if error.is_null() {
            "unknown dlopen error".to_owned()
        } else {
            unsafe { CStr::from_ptr(error) }
                .to_string_lossy()
                .into_owned()
        }
    }

    fn vm_from_al_loader() -> Result<JavaVM, String> {
        unsafe {
            let mut library = std::ptr::null_mut();
            let mut symbol = dlsym(RTLD_DEFAULT, c"AL_LuaGetJNIEnv".as_ptr());
            if symbol.is_null() {
                library = dlopen(c"liballoader.so".as_ptr(), RTLD_NOW | RTLD_NOLOAD);
                if library.is_null() {
                    return Err(format!(
                        "AL_LuaGetJNIEnv is not exported and liballoader.so is not loaded ({})",
                        dl_error()
                    ));
                }
                symbol = dlsym(library, c"AL_LuaGetJNIEnv".as_ptr());
            }
            if symbol.is_null() {
                let error = dl_error();
                if !library.is_null() {
                    dlclose(library);
                }
                return Err(format!("AL_LuaGetJNIEnv is not exported ({error})"));
            }

            let get_env: GetJniEnvFn = std::mem::transmute(symbol);
            let raw = get_env();
            if !library.is_null() {
                dlclose(library);
            }
            if raw.is_null() {
                return Err("AL_LuaGetJNIEnv returned a null JNIEnv".to_owned());
            }
            let env = JNIEnv::from_raw(raw)
                .map_err(|error| format!("AL_LuaGetJNIEnv returned an invalid JNIEnv ({error})"))?;
            env.get_java_vm()
                .map_err(|error| format!("get_java_vm failed ({error})"))
        }
    }

    fn vm_from_nativehelper() -> Result<JavaVM, String> {
        unsafe {
            let mut library = std::ptr::null_mut();
            let mut symbol = dlsym(RTLD_DEFAULT, c"JNI_GetCreatedJavaVMs".as_ptr());
            if symbol.is_null() {
                library = dlopen(c"libnativehelper.so".as_ptr(), RTLD_NOW | RTLD_NOLOAD);
                if library.is_null() {
                    library = dlopen(c"libnativehelper.so".as_ptr(), RTLD_NOW);
                }
                if library.is_null() {
                    return Err(format!(
                        "libnativehelper.so is not available ({})",
                        dl_error()
                    ));
                }
                symbol = dlsym(library, c"JNI_GetCreatedJavaVMs".as_ptr());
            }
            if symbol.is_null() {
                let error = dl_error();
                if !library.is_null() {
                    dlclose(library);
                }
                return Err(format!("JNI_GetCreatedJavaVMs is not exported ({error})"));
            }

            let get_created: GetCreatedJavaVmsFn = std::mem::transmute(symbol);
            let mut raw: *mut ::jni::sys::JavaVM = std::ptr::null_mut();
            let mut count: i32 = 0;
            let status = get_created(&mut raw, 1, &mut count);
            if !library.is_null() {
                dlclose(library);
            }
            if status != JNI_OK {
                return Err(format!("JNI_GetCreatedJavaVMs returned {status}"));
            }
            if count < 1 || raw.is_null() {
                return Err("JNI_GetCreatedJavaVMs found no VM".to_owned());
            }
            JavaVM::from_raw(raw)
                .map_err(|error| format!("JNI_GetCreatedJavaVMs returned an invalid VM ({error})"))
        }
    }
}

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
