//! HarmonyOS C ABI around the meow-rs engine.
//!
//! ArkTS loads `libmeow.so`, whose NAPI layer calls these symbols. The
//! unix-socket protocol matches the existing ClashBox IPC so the UI process
//! can talk to either kernel.

mod config;
mod engine;
mod hilog;
mod ipc;
mod protect;
mod tun;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::OnceLock;

#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

/// The single meow-rs runtime in the VPN extension. Four workers leave CPU
/// capacity for ArkTS/NAPI while retaining parallel TUN, DNS and proxy I/O.
/// The user can choose 1–16 workers; a runtime cannot be resized after init.
const DEFAULT_WORKER_THREADS: usize = 4;
const MIN_WORKER_THREADS: i32 = 1;
const MAX_WORKER_THREADS: i32 = 16;

fn worker_threads(configured: i32) -> usize {
    if (MIN_WORKER_THREADS..=MAX_WORKER_THREADS).contains(&configured) {
        configured as usize
    } else {
        crate::hilog::warn(&format!(
            "invalid worker count {configured}, fallback to {DEFAULT_WORKER_THREADS}"
        ));
        DEFAULT_WORKER_THREADS
    }
}

fn reclaim_worker() {
    unsafe extern "C" {
        fn mi_collect(force: bool);
    }
    // SAFETY: mimalloc owns the calling Tokio worker's heap; collecting that
    // heap also drains frees deferred by other workers.
    unsafe { mi_collect(true) };
}

static RECLAIMER: OnceLock<meow_app::memory_reclaim::MemoryReclaimer> = OnceLock::new();

pub(crate) fn reclaimer() -> &'static meow_app::memory_reclaim::MemoryReclaimer {
    RECLAIMER.get_or_init(|| {
        meow_app::memory_reclaim::MemoryReclaimer::new(reclaim_worker, None)
    })
}

static CONFIGURED_WORKER_THREADS: AtomicI32 = AtomicI32::new(DEFAULT_WORKER_THREADS as i32);

pub(crate) fn runtime() -> &'static tokio::runtime::Runtime {
    static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        let workers = worker_threads(CONFIGURED_WORKER_THREADS.load(Ordering::Relaxed));
        crate::hilog::info(&format!("tokio runtime workers={workers}"));
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(workers)
            .on_thread_park(reclaimer().park_hook())
            .thread_name("meow-ohos")
            .build()
            .expect("tokio runtime")
    })
}

static VERSION: OnceLock<String> = OnceLock::new();

fn cstr<'a>(ptr: *const c_char) -> &'a str {
    if ptr.is_null() {
        return "";
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().unwrap_or("")
}

fn leak_c(text: String) -> *mut c_char {
    CString::new(text.replace('\0', "")).unwrap_or_default().into_raw()
}

#[no_mangle]
pub extern "C" fn meow_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    unsafe {
        drop(CString::from_raw(ptr));
    }
}

#[no_mangle]
pub extern "C" fn meow_init(home: *const c_char, version: *const c_char, worker_threads: i32) {
    let home = cstr(home).to_string();
    let version = cstr(version).to_string();
    CONFIGURED_WORKER_THREADS.store(worker_threads, Ordering::Relaxed);
    let _ = VERSION.set(if version.is_empty() {
        "meow-rs v0.33.1".to_string()
    } else {
        version
    });
    engine::init(&home);
}

#[no_mangle]
pub extern "C" fn meow_start_ipc(path: *const c_char) {
    ipc::start(cstr(path));
}

#[no_mangle]
pub extern "C" fn meow_start_tun(fd: i32) -> i32 {
    match tun::start(fd) {
        Ok(()) => 0,
        Err(err) => {
            tracing::error!("start tun failed: {err}");
            -1
        }
    }
}

#[no_mangle]
pub extern "C" fn meow_stop_tun() {
    tun::stop();
}

#[no_mangle]
pub extern "C" fn meow_set_fd_map(id: i32) {
    protect::complete(id);
}

#[no_mangle]
pub extern "C" fn meow_get_vpn_options() -> *mut c_char {
    leak_c(engine::vpn_options_json())
}

#[no_mangle]
pub extern "C" fn meow_start_listener() {
    engine::set_listener(true);
}

#[no_mangle]
pub extern "C" fn meow_stop_listener() {
    engine::set_listener(false);
}

#[no_mangle]
pub extern "C" fn meow_update_dns(list: *const c_char) {
    engine::update_system_dns(cstr(list));
}

#[no_mangle]
pub extern "C" fn meow_close_connections() -> *mut c_char {
    engine::close_connections();
    leak_c(String::new())
}

#[no_mangle]
pub extern "C" fn meow_force_gc() {
    engine::force_gc();
}

#[no_mangle]
pub extern "C" fn meow_get_proxies() -> *mut c_char {
    leak_c(engine::proxies_json())
}

#[no_mangle]
pub extern "C" fn meow_get_traffic() -> *mut c_char {
    leak_c(engine::traffic_json(false))
}

#[no_mangle]
pub extern "C" fn meow_get_total_traffic() -> *mut c_char {
    leak_c(engine::traffic_json(true))
}

#[no_mangle]
pub extern "C" fn meow_version() -> *mut c_char {
    leak_c(
        VERSION
            .get()
            .cloned()
            .unwrap_or_else(|| "meow-rs v0.33.1".to_string()),
    )
}
