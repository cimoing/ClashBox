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

use std::cell::Cell;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_long};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Once, OnceLock};
use std::time::Instant;

#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

unsafe extern "C" {
    fn mi_collect(force: bool);
    fn mi_option_get(option: i32) -> c_long;
    fn mi_option_set(option: i32, value: c_long);
}

// mi_option_t indices from vendored libmimalloc-sys 0.1.49 mimalloc v2 mimalloc.h
// (stable since mimalloc v2.0). Verified at runtime by configure_mimalloc()
// before any option is modified.
const MI_OPTION_PURGE_DECOMMITS: i32 = 5;
const MI_OPTION_PURGE_DELAY: i32 = 15;
const MI_OPTION_ARENA_RESERVE: i32 = 23;
const MI_OPTION_ARENA_PURGE_MULT: i32 = 24;

/// Tune mimalloc so freed pages are actually decommitted (MADV_DONTNEED) and
/// arena-level purges are not delayed 10x longer than page purges (default 10).
fn configure_mimalloc() {
    static CONFIGURED: Once = Once::new();
    CONFIGURED.call_once(|| {
        // SAFETY: all indices are validated against plausible defaults before
        // calling mi_option_set; both APIs are exported by libmimalloc-sys.
        unsafe {
            let purge_delay = mi_option_get(MI_OPTION_PURGE_DELAY);
            let decommits = mi_option_get(MI_OPTION_PURGE_DECOMMITS);
            let arena_mult = mi_option_get(MI_OPTION_ARENA_PURGE_MULT);
            let arena_reserve_kib = mi_option_get(MI_OPTION_ARENA_RESERVE);
            crate::hilog::info(&format!(
                "mimalloc options before: purge_delay={purge_delay}ms, decommits={decommits}, \
                 arena_purge_mult={arena_mult}, arena_reserve={arena_reserve_kib}KiB"
            ));
            // Index sanity guard: a 64-bit arena reservation is at least 1 MiB
            // (normally 1 GiB = 1048576 KiB) and purge delay is -1..=60000ms.
            if arena_reserve_kib < 1024 || !(-1..=60_000).contains(&purge_delay) {
                crate::hilog::warn("mimalloc option index sanity check failed, keep defaults");
                return;
            }
            mi_option_set(MI_OPTION_PURGE_DECOMMITS, 1);
            if purge_delay < 0 || purge_delay > 50 {
                mi_option_set(MI_OPTION_PURGE_DELAY, 20);
            }
            mi_option_set(MI_OPTION_ARENA_PURGE_MULT, 1);
            crate::hilog::info(&format!(
                "mimalloc options after: purge_delay={}ms, decommits={}, arena_purge_mult={}",
                mi_option_get(MI_OPTION_PURGE_DELAY),
                mi_option_get(MI_OPTION_PURGE_DECOMMITS),
                mi_option_get(MI_OPTION_ARENA_PURGE_MULT),
            ));
        }
    });
}

fn monotonic_millis() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64
}

thread_local! {
    static LAST_IDLE_COLLECT_MS: Cell<u64> = const { Cell::new(0) };
}

/// Normal Tokio parks do not advance the scavenger epoch, so without this hook
/// cross-thread frees and retired pages sit in worker heaps between sweeps.
/// Do a non-forcing collect at most once every 3s per thread when parking.
fn collect_idle_thread_if_due() {
    const MIN_INTERVAL_MS: u64 = 3_000;
    let now = monotonic_millis();
    let due = LAST_IDLE_COLLECT_MS.with(|slot| {
        let prev = slot.get();
        if now.saturating_sub(prev) >= MIN_INTERVAL_MS {
            slot.set(now);
            true
        } else {
            false
        }
    });
    if due {
        // SAFETY: mi_collect operates on the calling thread's mimalloc heap and
        // drains its delayed cross-thread free queue; force=false respects
        // purge_delay so it never thrashes madvise during bursty traffic.
        unsafe { mi_collect(false) };
    }
}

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
    // SAFETY: mimalloc owns the calling Tokio worker's heap; collecting that
    // heap also drains frees deferred by other workers.
    unsafe { mi_collect(true) };
}

fn reclaim_after_workers() {
    // SAFETY: runs on the sweep's spawn_blocking thread, collecting transient
    // parsing/allocation buffers owned by blocking-pool threads.
    unsafe { mi_collect(true) };
}

static RECLAIMER: OnceLock<meow_app::memory_reclaim::MemoryReclaimer> = OnceLock::new();

pub(crate) fn reclaimer() -> &'static meow_app::memory_reclaim::MemoryReclaimer {
    RECLAIMER.get_or_init(|| {
        meow_app::memory_reclaim::MemoryReclaimer::new(reclaim_worker, Some(reclaim_after_workers))
    })
}

static CONFIGURED_WORKER_THREADS: AtomicI32 = AtomicI32::new(DEFAULT_WORKER_THREADS as i32);

pub(crate) fn runtime() -> &'static tokio::runtime::Runtime {
    static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        configure_mimalloc();
        let workers = worker_threads(CONFIGURED_WORKER_THREADS.load(Ordering::Relaxed));
        crate::hilog::info(&format!("tokio runtime workers={workers}"));
        let epoch_park_hook = reclaimer().park_hook();
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(workers)
            .on_thread_park(move || {
                epoch_park_hook();
                collect_idle_thread_if_due();
            })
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
    configure_mimalloc();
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
