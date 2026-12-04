//! HTTP request queue with safe request ownership.
//!
//! The Lua side polls `sp_http_state` and releases finished requests. A worker
//! holds its own `Arc<Request>` while the network call is running, so a release
//! can never free memory that the worker still uses.

use crate::ffi::{copy_text_slice, panic_message};
use crate::http_client::HttpClient;
use crate::jni::get_vm;
use std::collections::VecDeque;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard};

pub const MAX_REQUESTS: usize = 16;
pub const MAX_URL: usize = 8192;
pub const MAX_POST: usize = 64 * 1024;
pub const MAX_HEADERS: usize = 3072;
const HTTP_WORKERS: usize = 3;

pub const PENDING: i32 = 0;
pub const RUNNING: i32 = 1;
pub const DONE: i32 = 2;
pub const FAILED: i32 = 3;

#[derive(Default)]
struct RequestResult {
    state: i32,
    status: i32,
    body: Vec<u8>,
    error: String,
}

struct Request {
    id: i32,
    method: String,
    url: String,
    headers: String,
    input: Vec<u8>,
    result: Mutex<RequestResult>,
}

impl Request {
    fn new(method: &str, url: &str, headers: &str, input: Vec<u8>) -> Self {
        Self {
            id: 0,
            method: truncate(method, 7),
            url: truncate(url, MAX_URL - 1),
            headers: truncate(headers, MAX_HEADERS - 1),
            input,
            result: Mutex::new(RequestResult::default()),
        }
    }
}

struct Inner {
    slots: Vec<Option<Arc<Request>>>,
    queue: VecDeque<Arc<Request>>,
    next_id: i32,
    generation: u64,
    live_generation: u64,
    live_workers: usize,
    started: bool,
}

impl Inner {
    fn new() -> Self {
        Self {
            slots: vec![None; MAX_REQUESTS],
            queue: VecDeque::new(),
            next_id: 0,
            generation: 0,
            live_generation: 0,
            live_workers: 0,
            started: false,
        }
    }

    fn insert(&mut self, mut request: Request) -> Result<i32, i32> {
        let Some(slot) = self.slots.iter().position(Option::is_none) else {
            return Err(-2);
        };
        self.next_id = self.next_id.wrapping_add(1);
        request.id = self.next_id;
        let id = request.id;
        let request = Arc::new(request);
        self.slots[slot] = Some(Arc::clone(&request));
        self.queue.push_back(request);
        Ok(id)
    }

    fn find(&self, id: i32) -> Option<Arc<Request>> {
        self.slots
            .iter()
            .flatten()
            .find(|request| request.id == id)
            .cloned()
    }

    fn remove(&mut self, id: i32) {
        if let Some(slot) = self
            .slots
            .iter()
            .position(|slot| slot.as_ref().is_some_and(|request| request.id == id))
        {
            self.slots[slot] = None;
        }
        self.queue.retain(|request| request.id != id);
    }

    fn release(&mut self, id: i32) -> i32 {
        let Some(slot) = self
            .slots
            .iter()
            .position(|slot| slot.as_ref().is_some_and(|request| request.id == id))
        else {
            return -1;
        };
        let Some(request) = self.slots[slot].clone() else {
            return -1;
        };
        let state = lock_result(&request).state;
        if state == PENDING || state == RUNNING {
            return -1;
        }
        self.slots[slot] = None;
        0
    }

    fn shutdown(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.queue.clear();
        self.slots.fill(None);
        self.started = false;
        self.live_generation = self.generation;
        self.live_workers = 0;
    }
}

static QUEUE: LazyLock<Mutex<Inner>> = LazyLock::new(|| Mutex::new(Inner::new()));
static WAKE: Condvar = Condvar::new();

fn lock_queue() -> MutexGuard<'static, Inner> {
    QUEUE
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn lock_result(request: &Request) -> MutexGuard<'_, RequestResult> {
    request
        .result
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn truncate(text: &str, maximum: usize) -> String {
    if text.len() <= maximum {
        return text.to_owned();
    }
    let mut end = maximum;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

/// Enqueues a request. Returns the request id or one of the original negative
/// error codes: `-1` invalid arguments, `-2` queue full, `-3` no JavaVM,
/// `-4` allocation failure, `-5` worker creation failure.
pub fn enqueue(method: &str, url: &str, headers: &str, body: &[u8]) -> i32 {
    if url.is_empty() || body.len() > MAX_POST {
        return -1;
    }
    if get_vm().is_none() {
        return -3;
    }

    let mut input = Vec::new();
    if !body.is_empty() {
        if input.try_reserve_exact(body.len()).is_err() {
            return -4;
        }
        input.extend_from_slice(body);
    }

    let request = Request::new(method, url, headers, input);
    let mut inner = lock_queue();
    let id = match inner.insert(request) {
        Ok(id) => id,
        Err(code) => return code,
    };

    if !inner.started && !start_workers(&mut inner) {
        inner.remove(id);
        return -5;
    }

    WAKE.notify_all();
    id
}

fn start_workers(inner: &mut Inner) -> bool {
    let generation = inner.generation;
    inner.live_generation = generation;
    inner.live_workers = 0;
    inner.started = true;

    let mut created = 0;
    for index in 0..HTTP_WORKERS {
        let result = std::thread::Builder::new()
            .name(format!("spaudio-http-{index}"))
            .spawn(move || worker(generation));
        match result {
            Ok(_) => created += 1,
            Err(error) => crate::log::error(&format!("HTTP worker create failed: {error}")),
        }
    }

    if created == 0 {
        inner.started = false;
        return false;
    }
    inner.live_workers = created;
    true
}

fn worker(generation: u64) {
    let Some(vm) = get_vm() else {
        fail_all(generation, "java vm unavailable");
        worker_exit(generation);
        return;
    };

    let mut env = match vm.attach_current_thread() {
        Ok(env) => env,
        Err(error) => {
            fail_all(generation, &format!("attach java thread failed: {error}"));
            worker_exit(generation);
            return;
        }
    };

    let client = match HttpClient::new(&mut env) {
        Ok(client) => client,
        Err(error) => {
            fail_all(generation, &error);
            worker_exit(generation);
            return;
        }
    };

    loop {
        let request = {
            let mut inner = lock_queue();
            loop {
                if inner.generation != generation {
                    break None;
                }
                if let Some(request) = inner.queue.pop_front() {
                    break Some(request);
                }
                inner = WAKE
                    .wait(inner)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
            }
        };
        let Some(request) = request else {
            break;
        };

        lock_result(&request).state = RUNNING;
        let response = catch_unwind(AssertUnwindSafe(|| {
            client.request(
                &mut env,
                &request.method,
                &request.url,
                &request.headers,
                &request.input,
            )
        }));
        let response = match response {
            Ok(response) => response,
            Err(payload) => Err(format!(
                "panic in http worker: {}",
                panic_message(payload.as_ref())
            )),
        };

        let mut result = lock_result(&request);
        match response {
            Ok(response) => {
                result.status = response.status;
                result.body = response.body;
                result.state = DONE;
            }
            Err(error) => {
                result.status = 0;
                result.error = error;
                result.state = FAILED;
            }
        }
    }

    worker_exit(generation);
}

fn fail_all(generation: u64, message: &str) {
    let mut inner = lock_queue();
    if inner.generation != generation {
        return;
    }
    for request in inner.slots.iter().flatten() {
        let mut result = lock_result(request);
        if result.state == PENDING || result.state == RUNNING {
            result.state = FAILED;
            result.error = message.to_owned();
        }
    }
    inner.queue.clear();
}

fn worker_exit(generation: u64) {
    let mut inner = lock_queue();
    if inner.live_generation == generation {
        inner.live_workers = inner.live_workers.saturating_sub(1);
        if inner.live_workers == 0 {
            inner.started = false;
        }
    }
}

pub fn http_state(id: i32) -> i32 {
    let request = lock_queue().find(id);
    match request {
        Some(request) => lock_result(&request).state,
        None => -1,
    }
}

pub fn http_status(id: i32) -> i32 {
    let request = lock_queue().find(id);
    match request {
        Some(request) => lock_result(&request).status,
        None => -1,
    }
}

pub fn http_size(id: i32) -> i32 {
    let request = lock_queue().find(id);
    match request {
        Some(request) => {
            let result = lock_result(&request);
            if result.state == DONE {
                result.body.len() as i32
            } else {
                -1
            }
        }
        None => -1,
    }
}

/// Copies a finished response body into `out`.
///
/// # Safety
///
/// `out` must be null or point to a writable buffer of at least `capacity`
/// bytes.
pub unsafe fn http_read(id: i32, out: *mut u8, capacity: usize) -> i32 {
    if out.is_null() || capacity == 0 {
        return -1;
    }
    let Some(request) = lock_queue().find(id) else {
        return -1;
    };
    let result = lock_result(&request);
    if result.state != DONE {
        return -1;
    }
    let length = result.body.len().min(capacity);
    if length > 0 {
        std::ptr::copy_nonoverlapping(result.body.as_ptr(), out, length);
    }
    length as i32
}

pub fn http_error(id: i32, out: &mut [u8]) -> i32 {
    if out.is_empty() {
        return 0;
    }
    let Some(request) = lock_queue().find(id) else {
        return 0;
    };
    let result = lock_result(&request);
    if result.error.is_empty() {
        return 0;
    }
    copy_text_slice(out, &result.error);
    1
}

pub fn http_release(id: i32) -> i32 {
    lock_queue().release(id)
}

/// Stops all workers and drops every slot. New requests start a fresh
/// generation, which lets the Lua terminate handler shut the engine down and
/// still allows a later re-initialization.
pub fn shutdown() {
    lock_queue().shutdown();
    WAKE.notify_all();
}

#[cfg(test)]
mod tests {
    use super::{lock_result, Inner, Request, DONE, MAX_REQUESTS, PENDING, RUNNING};

    fn request(url: &str) -> Request {
        Request::new("GET", url, "", Vec::new())
    }

    #[test]
    fn rejects_the_seventeenth_request() {
        let mut inner = Inner::new();
        for index in 0..MAX_REQUESTS {
            assert!(inner
                .insert(request(&format!("https://example.com/{index}")))
                .is_ok());
        }
        assert_eq!(
            inner.insert(request("https://example.com/overflow")),
            Err(-2)
        );
    }

    #[test]
    fn release_frees_a_finished_slot() {
        let mut inner = Inner::new();
        let id = inner.insert(request("https://example.com/done")).unwrap();
        let slot = inner.slots.iter().position(Option::is_some).unwrap();
        lock_result(inner.slots[slot].as_ref().unwrap()).state = DONE;
        assert_eq!(inner.release(id), 0);
        assert!(inner.slots[slot].is_none());
        assert!(inner.insert(request("https://example.com/next")).is_ok());
    }

    #[test]
    fn release_refuses_pending_and_running() {
        let mut inner = Inner::new();
        let pending = inner
            .insert(request("https://example.com/pending"))
            .unwrap();
        assert_eq!(inner.release(pending), -1);

        let running = inner
            .insert(request("https://example.com/running"))
            .unwrap();
        let slot = inner
            .slots
            .iter()
            .position(|slot| slot.as_ref().is_some_and(|request| request.id == running))
            .unwrap();
        lock_result(inner.slots[slot].as_ref().unwrap()).state = RUNNING;
        assert_eq!(inner.release(running), -1);
        assert_eq!(
            lock_result(inner.slots[slot].as_ref().unwrap()).state,
            RUNNING
        );
    }

    #[test]
    fn unknown_ids_are_rejected() {
        let mut inner = Inner::new();
        assert_eq!(inner.release(999), -1);
        assert!(inner.find(999).is_none());
    }

    #[test]
    fn shutdown_clears_slots_and_bumps_generation() {
        let mut inner = Inner::new();
        let id = inner.insert(request("https://example.com/a")).unwrap();
        let slot = inner
            .slots
            .iter()
            .position(|slot| slot.as_ref().is_some_and(|request| request.id == id))
            .unwrap();
        lock_result(inner.slots[slot].as_ref().unwrap()).state = PENDING;
        let generation = inner.generation;

        inner.shutdown();

        assert_eq!(inner.generation, generation + 1);
        assert!(inner.slots.iter().all(Option::is_none));
        assert!(inner.queue.is_empty());
        assert!(!inner.started);
        assert!(inner.insert(request("https://example.com/after")).is_ok());
    }
}
