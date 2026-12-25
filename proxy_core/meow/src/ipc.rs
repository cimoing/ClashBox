//! ClashBox unix-socket RPC. One request per connection, except startClash
//! and log observers, which stay open and push later messages.

use crate::engine;
use crate::protect;
use crate::tun;
use serde::Deserialize;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

#[derive(Deserialize)]
struct RpcRequest {
    #[serde(default)]
    key: i64,
    method: i64,
    #[serde(default)]
    params: Vec<Value>,
}

pub fn start(path: &str) {
    let path = path.to_string();
    thread::Builder::new()
        .name("meow-ipc".into())
        .spawn(move || serve(&path))
        .ok();
}

fn serve(path: &str) {
    let _ = std::fs::remove_file(path);
    let listener = match UnixListener::bind(path) {
        Ok(listener) => listener,
        Err(err) => {
            tracing::error!("ipc bind {path} failed: {err}");
            return;
        }
    };
    tracing::info!("ipc listening on {path}");
    for conn in listener.incoming() {
        match conn {
            Ok(stream) => {
                thread::spawn(move || handle(stream));
            }
            Err(err) => tracing::warn!("ipc accept failed: {err}"),
        }
    }
}

const MAX_REQUEST_BYTES: usize = 4 * 1024 * 1024;
const REQUEST_READ_TIMEOUT: Duration = Duration::from_secs(15);

fn handle(mut stream: UnixStream) {
    // LocalSocket 可能拆包/粘包，单次 read 也不保证读满 64KB；循环读到完整 JSON 或 EOF 分隔符。
    stream
        .set_read_timeout(Some(REQUEST_READ_TIMEOUT))
        .ok();
    let mut buf: Vec<u8> = Vec::with_capacity(8192);
    let mut chunk = [0u8; 64 * 1024];
    let req: RpcRequest = loop {
        // 优先按纯 JSON 解析（兼容不含 EOF 的客户端），再尝试剥离末尾 EOF 分隔符；
        // 只在错误为 is_eof()（数据尚未收齐）时继续读，避免字符串内容里含 "EOF" 被误截断。
        let trimmed_end = buf
            .iter()
            .rposition(|b| !b.is_ascii_whitespace())
            .map(|i| i + 1)
            .unwrap_or(0);
        let trimmed = &buf[..trimmed_end];
        let candidate: &[u8] = trimmed.strip_suffix(b"EOF").unwrap_or(trimmed);
        match serde_json::from_slice::<RpcRequest>(candidate) {
            Ok(req) => break req,
            Err(err) if !err.is_eof() => {
                let _ = write_result(&mut stream, 0, 0, "", &err.to_string());
                return;
            }
            Err(_) => {}
        }
        let n = match stream.read(&mut chunk) {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        buf.extend_from_slice(&chunk[..n]);
        if buf.len() > MAX_REQUEST_BYTES {
            let _ = write_result(&mut stream, 0, 0, "", "request too large");
            return;
        }
    };
    // 后续长连接（startClash 收关闭信号 / observe_logs 推流）不能带读超时，否则空闲 15s 会误断开。
    stream.set_read_timeout(None).ok();
    match req.method {
        13 => start_clash(stream, req),
        23 => observe_logs(stream, req),
        _ => {
            let (result, error) = dispatch(&req);
            let _ = write_result(&mut stream, req.key, req.method, &result, &error);
        }
    }
}

fn start_clash(mut stream: UnixStream, req: RpcRequest) {
    let fd = req
        .params
        .first()
        .and_then(Value::as_i64)
        .unwrap_or(-1) as i32;
    let cloned = stream.try_clone();
    if cloned.is_err() {
        crate::hilog::error("startClash protect socket clone failed");
    }
    let writer = Arc::new(parking_lot::Mutex::new(cloned.ok()));
    let writer_for_protect = Arc::clone(&writer);
    protect::set_emitter(Some(Arc::new(move |id, value| {
        let payload = json!({"id": id, "value": value}).to_string();
        let frame = json!({"result": payload, "error": ""}).to_string() + "EOF";
        if let Some(conn) = writer_for_protect.lock().as_mut() {
            if let Err(err) = conn.write_all(frame.as_bytes()).and_then(|_| conn.flush()) {
                crate::hilog::error(&format!("protect emit failed id={id} fd={value}: {err}"));
            }
        } else {
            crate::hilog::error(&format!("protect emit skipped, socket closed id={id} fd={value}"));
        }
    })));
    match tun::start(fd) {
        Ok(()) => {
            // tun::start stops a previous session first, and that stop
            // clears the protect flag. Enable it only after the new loop
            // is running.
            protect::set_tun_active(true);
            engine::mark_started();
            crate::hilog::info(&format!("startClash ok fd={fd}"));
            // 明确回 startClash 成功确认帧，与 protect 帧共用同一把 writer 锁，避免字节流交错。
            // 帧带 method 字段，ArkTS 侧据此与 protect 推送帧（只有 result/error）区分。
            if let Some(conn) = writer.lock().as_mut() {
                let _ = write_result(conn, req.key, req.method, "ok", "");
            }
        }
        Err(err) => {
            protect::set_tun_active(false);
            crate::hilog::error(&format!("startClash failed fd={fd}: {err}"));
            let _ = write_result(&mut stream, req.key, req.method, "", &err);
        }
    }
    // Keep the connection open so protect requests can be pushed until the
    // VPN side closes it on stop.
    let mut sink = [0u8; 8];
    loop {
        match stream.read(&mut sink) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
    }
    protect::set_emitter(None);
}

fn observe_logs(mut stream: UnixStream, req: RpcRequest) {
    let mut events = crate::hilog::subscribe();
    let line = engine::log_line("info", "meow-rs log observer attached", engine::now_ms() as u64);
    if write_result(&mut stream, req.key, req.method, &line, "").is_err() {
        return;
    }
    loop {
        let event = match events.blocking_recv() {
            Ok(event) => event,
            // The observer fell behind and missed some lines; the newest ones follow.
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
            Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
        };
        let line = engine::log_line(event.level, &event.payload, event.time);
        if write_result(&mut stream, req.key, req.method, &line, "").is_err() {
            break;
        }
    }
}

fn dispatch(req: &RpcRequest) -> (String, String) {
    let result = match req.method {
        0 => engine::traffic_json(false),
        2 => engine::traffic_json(true),
        3 => engine::proxies_json(),
        4 => engine::providers_json(),
        5 => {
            let group = param_str(req, 0);
            let name = param_str(req, 1);
            engine::change_proxy(&group, &name)
        }
        6 => {
            let name = param_str(req, 0);
            let timeout = param_i64(req, 1).unwrap_or(5000);
            let url = param_str(req, 2);
            engine::delay_test(&name, timeout, &url)
        }
        9 => engine::connections_json(),
        10 => {
            engine::close_connection(&param_str(req, 0));
            String::new()
        }
        11 => {
            engine::close_connections();
            "[]".to_string()
        }
        12 => engine::load_request(&param_str(req, 0)),
        14 => {
            tun::stop();
            engine::mark_stopped();
            String::new()
        }
        15 => engine::validate_file(&param_str(req, 0)),
        16 => {
            engine::force_gc();
            String::new()
        }
        // Method numbers must match ClashRpcType in IClashManager.ts and
        // the Go iota list in ipc.go. A one-slot shift here makes
        // downloadConfig return empty and VpnConfigInited report runtime.
        17 => String::new(), // getCountryCode
        18 => String::new(), // updateGeoData
        20 => engine::requests_json(),
        21 => {
            engine::clear_requests();
            String::new()
        }
        24 => engine::vpn_options_json(),
        25 => match engine::set_option_state(&param_str(req, 0)) {
            Ok(()) => String::new(),
            Err(err) => return (String::new(), err),
        },
        26 => engine::runtime_ms(),
        27 => engine::config_inited().to_string(),
        28 => String::new(), // SetNetInterfaces：邻居表仅旧内核进程匹配使用，切网 DNS 由 updateDns 负责
        29 => match download(&param_str(req, 0), &param_str(req, 1), &param_str(req, 2)) {
            Ok(meta) => meta,
            Err(err) => return (String::new(), err),
        },
        30 => {
            engine::update_system_dns(&param_str(req, 0));
            String::new()
        }
        31 => String::new(), // healthCheckAll
        32 => engine::delay_test_batch(&param_str(req, 0)),
        33 => "meow-rs v0.33.1".to_string(),
        _ => return (String::new(), "未知请求".to_string()),
    };
    // Load returns the error text in Result on the Go side. Empty means ok.
    if req.method == 12 && !result.is_empty() {
        (result, String::new())
    } else {
        (result, String::new())
    }
}

fn download(url: &str, agent: &str, path: &str) -> Result<String, String> {
    crate::hilog::info(&format!(
        "download start url_len={} agent_len={} path={path}",
        url.len(),
        agent.len()
    ));
    if path.is_empty() {
        crate::hilog::error("download failed: filePath is empty");
        return Err("filePath is empty".to_string());
    }
    if url.is_empty() {
        crate::hilog::error("download failed: url is empty");
        return Err("url is empty".to_string());
    }
    let mut req = ureq::get(url).timeout(std::time::Duration::from_secs(20));
    if !agent.is_empty() {
        req = req.set("User-Agent", agent);
    }
    let resp = req.call().map_err(|e| {
        let message = e.to_string();
        crate::hilog::error(&format!("download request failed: {message}"));
        message
    })?;
    let status = resp.status();
    let disposition = resp.header("content-disposition").unwrap_or("").to_string();
    let userinfo = resp
        .header("subscription-userinfo")
        .unwrap_or("")
        .to_string();
    let mut body = Vec::new();
    resp.into_reader()
        .read_to_end(&mut body)
        .map_err(|e| {
            let message = e.to_string();
            crate::hilog::error(&format!("download read body failed: {message}"));
            message
        })?;
    if let Some(parent) = std::path::Path::new(path).parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    std::fs::write(path, &body).map_err(|e| {
        let message = e.to_string();
        crate::hilog::error(&format!("download write failed: {message}"));
        message
    })?;
    crate::hilog::info(&format!(
        "download ok status={status} bytes={} disposition_len={} userinfo_len={}",
        body.len(),
        disposition.len(),
        userinfo.len()
    ));
    Ok(json!({
        "content-disposition": disposition,
        "subscription-userinfo": userinfo
    })
    .to_string())
}

fn write_result(
    stream: &mut UnixStream,
    key: i64,
    method: i64,
    result: &str,
    error: &str,
) -> std::io::Result<()> {
    let frame = json!({
        "key": key,
        "method": method,
        "result": result,
        "error": error
    })
    .to_string()
        + "EOF";
    stream.write_all(frame.as_bytes())?;
    stream.flush()
}

fn param_str(req: &RpcRequest, index: usize) -> String {
    match req.params.get(index) {
        Some(Value::String(text)) => text.clone(),
        Some(Value::Number(num)) => num.to_string(),
        Some(Value::Bool(flag)) => flag.to_string(),
        _ => String::new(),
    }
}

fn param_i64(req: &RpcRequest, index: usize) -> Option<i64> {
    match req.params.get(index) {
        Some(Value::Number(num)) => num.as_i64().or_else(|| num.as_f64().map(|v| v as i64)),
        Some(Value::String(text)) => text.parse().ok(),
        _ => None,
    }
}
