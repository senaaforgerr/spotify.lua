//! Native audio and HTTP engine for `spotify.lua`.
//!
//! The crate is loaded with LuaJIT FFI, so the exported `sp_*` functions are
//! the public contract. Everything else stays private to the crate.

pub mod buffer;
pub mod exports;
pub mod ffi;
pub mod http_client;
pub mod http_queue;
pub mod intent;
pub mod jni;
pub mod log;
pub mod player;

pub use exports::*;
