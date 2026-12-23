//! Forward meow-rs diagnostics to HarmonyOS hilog (for DevEco) and to the
//! in-app log page, which observes the kernel through the IPC socket.

use std::ffi::CString;
use std::os::raw::c_char;
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::broadcast;

#[cfg(target_env = "ohos")]
extern "C" {
    fn OH_LOG_PrintMsg(
        log_type: i32,
        level: i32,
        domain: u32,
        tag: *const c_char,
        message: *const c_char,
    ) -> i32;
}

const LOG_APP: i32 = 0;
const LOG_INFO: i32 = 4;
const LOG_WARN: i32 = 5;
const LOG_ERROR: i32 = 6;
const DOMAIN: u32 = 0x3D00;

/// Lines a slow observer has not read yet. Older lines are dropped first so
/// that logging never holds up the dial path.
const CHANNEL_CAPACITY: usize = 1024;

/// Trace / debug = 1, info = 2, warning = 3, error = 4, silent = 5.
const DEFAULT_LEVEL: u8 = 2;

/// One log line, in the same shape as mihomo's `LogInfo`.
#[derive(Clone)]
pub struct LogEvent {
    pub level: &'static str,
    pub payload: String,
    pub time: u64,
}

fn sender() -> &'static broadcast::Sender<LogEvent> {
    static SENDER: OnceLock<broadcast::Sender<LogEvent>> = OnceLock::new();
    SENDER.get_or_init(|| broadcast::channel(CHANNEL_CAPACITY).0)
}

/// Receive every later log line. The IPC log observer forwards each event
/// to the app.
pub fn subscribe() -> broadcast::Receiver<LogEvent> {
    sender().subscribe()
}

/// Apply the profile's `log-level` to the in-app log page. hilog keeps
/// receiving everything, so DevEco is unaffected.
pub fn set_level(name: &str) {
    LEVEL.store(level_rank(name), Ordering::Relaxed);
}

static LEVEL: AtomicU8 = AtomicU8::new(DEFAULT_LEVEL);

fn level_rank(name: &str) -> u8 {
    match name.trim().to_ascii_lowercase().as_str() {
        "trace" | "debug" => 1,
        "warning" | "warn" => 3,
        "error" => 4,
        "silent" => 5,
        _ => DEFAULT_LEVEL,
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn emit(level: i32, message: &str) {
    print(level, message);
    // The kernel's own warnings and failures matter on the log page too. Its
    // informational lines are per-packet chatter, so only `tracing` events and
    // warnings are forwarded.
    if level == LOG_WARN || level == LOG_ERROR {
        observe(level, message);
    }
}

fn print(level: i32, message: &str) {
    let tag = CString::new("meow").unwrap_or_default();
    let text = CString::new(message.replace('\0', "")).unwrap_or_default();
    #[cfg(target_env = "ohos")]
    unsafe {
        OH_LOG_PrintMsg(LOG_APP, level, DOMAIN, tag.as_ptr(), text.as_ptr());
    }
    #[cfg(not(target_env = "ohos"))]
    {
        let _ = (level, tag, text);
        eprintln!("[meow] {message}");
    }
}

/// Hand one line to every observer, unless the configured `log-level`
/// filters it out. Sending never blocks; a slow observer misses old lines.
fn observe(level: i32, message: &str) {
    let rank = match level {
        LOG_ERROR => 4,
        LOG_WARN => 3,
        _ => 2,
    };
    if rank < LEVEL.load(Ordering::Relaxed) {
        return;
    }
    let name = match level {
        LOG_ERROR => "error",
        LOG_WARN => "warning",
        _ => "info",
    };
    let _ = sender().send(LogEvent {
        level: name,
        payload: message.to_string(),
        time: now_ms(),
    });
}

pub fn info(message: &str) {
    emit(LOG_INFO, message);
}

pub fn warn(message: &str) {
    emit(LOG_WARN, message);
}

pub fn error(message: &str) {
    emit(LOG_ERROR, message);
}

/// meow-rs reports rule matches and dial failures through `tracing`. The
/// in-app log page has no subscriber of its own, so the lines are captured
/// here: hilog always gets them, and every observer gets those at or above
/// the configured `log-level`.
pub fn install_tracing() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let _ = tracing::subscriber::set_global_default(HilogSubscriber);
    });
}

struct HilogSubscriber;

impl tracing::Subscriber for HilogSubscriber {
    fn enabled(&self, metadata: &tracing::Metadata<'_>) -> bool {
        *metadata.level() <= tracing::Level::INFO
    }

    fn new_span(&self, _span: &tracing::span::Attributes<'_>) -> tracing::span::Id {
        tracing::span::Id::from_u64(1)
    }

    fn record(&self, _span: &tracing::span::Id, _values: &tracing::span::Record<'_>) {}

    fn record_follows_from(&self, _span: &tracing::span::Id, _follows: &tracing::span::Id) {}

    fn event(&self, event: &tracing::Event<'_>) {
        let level = *event.metadata().level();
        let mut visitor = MessageVisitor(String::new());
        event.record(&mut visitor);
        if visitor.0.is_empty() {
            return;
        }
        let target = event.metadata().target();
        let line = if target.is_empty() {
            visitor.0
        } else {
            format!("{target}: {}", visitor.0)
        };
        let hilog_level = match level {
            tracing::Level::ERROR => LOG_ERROR,
            tracing::Level::WARN => LOG_WARN,
            _ => LOG_INFO,
        };
        print(hilog_level, &line);
        observe(hilog_level, &line);
    }

    fn enter(&self, _span: &tracing::span::Id) {}

    fn exit(&self, _span: &tracing::span::Id) {}
}

struct MessageVisitor(String);

impl tracing::field::Visit for MessageVisitor {
    fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
        if field.name() == "message" {
            self.0 = format!("{value:?}");
            if self.0.starts_with('"') && self.0.ends_with('"') && self.0.len() >= 2 {
                self.0 = self.0[1..self.0.len() - 1].to_string();
            }
        } else if self.0.is_empty() {
            self.0 = format!("{}={value:?}", field.name());
        } else {
            self.0.push_str(&format!(" {}={value:?}", field.name()));
        }
    }

    fn record_str(&mut self, field: &tracing::field::Field, value: &str) {
        if field.name() == "message" {
            self.0 = value.to_string();
        } else if self.0.is_empty() {
            self.0 = format!("{}={value}", field.name());
        } else {
            self.0.push_str(&format!(" {}={value}", field.name()));
        }
    }
}
