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
