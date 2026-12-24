//! Outbound fd protection for the HarmonyOS VPN extension.
//!
//! meow-rs refuses to open sockets on OpenHarmony until a protector is
//! installed. Before the TUN is up, protect is a no-op so config load can
//! still dial. After `startClash`, each fd is handed to ArkTS, which calls
//! `VpnConnection.protect` and then `setFdMap`.

use parking_lot::{Condvar, Mutex};
use std::collections::HashMap;
use std::io;
use std::os::fd::RawFd;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(5);

static TUN_ACTIVE: AtomicBool = AtomicBool::new(false);
static NEXT_ID: AtomicI32 = AtomicI32::new(1);

struct SlotState {
    done: bool,
    /// set_tun_active(false) 主动取消，与 complete(id) 的正常完成严格区分。
    /// 防止「停止后立刻重启」把 TUN_ACTIVE 重新置 true 后，被取消的旧请求误判为 protect 成功。
    cancelled: bool,
}

struct WaitSlot {
    state: Mutex<SlotState>,
    cv: Condvar,
}

static WAITERS: Mutex<Option<HashMap<i32, Arc<WaitSlot>>>> = Mutex::new(None);
static EMIT: Mutex<Option<Arc<dyn Fn(i32, i32) + Send + Sync>>> = Mutex::new(None);

struct HarmonyProtector;

impl meow_common::SocketProtector for HarmonyProtector {
    fn protect(&self, fd: RawFd) -> io::Result<()> {
        if !TUN_ACTIVE.load(Ordering::SeqCst) {
            return Ok(());
        }
        // The dial runs on a Tokio worker. Waiting here would pin that
        // worker until ArkTS finishes VpnConnection.protect.
        tokio::task::block_in_place(|| protect_blocking(fd))
    }
}

fn protect_blocking(fd: RawFd) -> io::Result<()> {
        let emit = EMIT.lock().clone();
        let Some(emit) = emit else {
            return Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "protect channel is not ready",
            ));
        };
        let id = NEXT_ID.fetch_add(1, Ordering::SeqCst);
        let slot = Arc::new(WaitSlot {
            state: Mutex::new(SlotState {
                done: false,
                cancelled: false,
            }),
            cv: Condvar::new(),
        });
        {
            let mut waiters = WAITERS.lock();
            waiters
                .get_or_insert_with(HashMap::new)
                .insert(id, Arc::clone(&slot));
        }
        crate::hilog::info(&format!("protect request id={id} fd={fd}"));
        emit(id, fd);
        let deadline = Instant::now() + WAIT;
        let mut state = slot.state.lock();
        while !state.done {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            slot.cv.wait_for(&mut state, left);
        }
        let finished = state.done;
        let cancelled = state.cancelled;
        drop(state);
        if let Some(map) = WAITERS.lock().as_mut() {
            map.remove(&id);
        }
        if cancelled || !TUN_ACTIVE.load(Ordering::SeqCst) {
            Err(io::Error::new(
                io::ErrorKind::NotConnected,
                format!("protect fd {fd} cancelled"),
            ))
        } else if finished {
            Ok(())
        } else {
            crate::hilog::error(&format!("protect fd {fd} id={id} timed out"));
            Err(io::Error::new(
                io::ErrorKind::TimedOut,
                format!("protect fd {fd} timed out"),
            ))
        }
}

pub fn install() {
    meow_common::set_socket_protector(Arc::new(HarmonyProtector));
}

pub fn set_tun_active(active: bool) {
    TUN_ACTIVE.store(active, Ordering::SeqCst);
    if !active {
        // The startClash socket owns the emitter. Clearing it here made a
        // TUN restart drop protect frames for the session that just started.
        if let Some(map) = WAITERS.lock().as_mut() {
            for slot in map.values() {
                {
                    let mut state = slot.state.lock();
                    state.done = true;
                    state.cancelled = true;
                }
                slot.cv.notify_all();
            }
            map.clear();
        }
    }
}

pub fn set_emitter(emit: Option<Arc<dyn Fn(i32, i32) + Send + Sync>>) {
    *EMIT.lock() = emit;
}

pub fn complete(id: i32) {
    let slot = WAITERS
        .lock()
        .as_ref()
        .and_then(|map| map.get(&id).cloned());
    if let Some(slot) = slot {
        {
            let mut state = slot.state.lock();
            if !state.cancelled {
                state.done = true;
            }
        }
        slot.cv.notify_all();
    }
}
