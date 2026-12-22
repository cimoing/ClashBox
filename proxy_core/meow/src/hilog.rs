//! Forward meow-rs diagnostics to HarmonyOS hilog so DevEco can show them.

use std::ffi::CString;
use std::os::raw::c_char;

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

fn emit(level: i32, message: &str) {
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

pub fn info(message: &str) {
    emit(LOG_INFO, message);
}

pub fn warn(message: &str) {
    emit(LOG_WARN, message);
}

pub fn error(message: &str) {
    emit(LOG_ERROR, message);
}

/// meow-rs reports rule matches and dial failures through `tracing`.
/// The HarmonyOS embed has no subscriber, so those lines never reach hilog.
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
        match *event.metadata().level() {
            tracing::Level::ERROR => error(&line),
            tracing::Level::WARN => warn(&line),
            _ => info(&line),
        }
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
