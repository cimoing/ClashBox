//! Engine lifecycle, config apply, proxy listing and delay tests.

use crate::runtime;
use meow_common::Proxy;
use meow_dns::ResolverHostHook;
use meow_tunnel::Tunnel;
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

static HOME: Mutex<String> = Mutex::new(String::new());
static STATE: Mutex<EngineState> = Mutex::new(EngineState::new());
static RECLAIM_GUARD: OnceLock<meow_app::memory_reclaim::ScavengerGuard> = OnceLock::new();

struct EngineState {
    tunnel: Option<Tunnel>,
    loaded: bool,
    listener: bool,
    started_at_ms: Option<u128>,
    test_url: String,
    vpn: VpnState,
}

struct VpnState {
    enable: bool,
    tun_ip: String,
    ipv6: bool,
    route_address: Vec<String>,
    access_mode: String,
    accept: Vec<String>,
    reject: Vec<String>,
    mtu: i32,
}

impl EngineState {
    const fn new() -> Self {
        Self {
            tunnel: None,
            loaded: false,
            listener: false,
            started_at_ms: None,
            test_url: String::new(),
            vpn: VpnState {
                enable: true,
                tun_ip: String::new(),
                ipv6: false,
                route_address: Vec::new(),
                access_mode: String::new(),
                accept: Vec::new(),
                reject: Vec::new(),
                mtu: 1400,
            },
        }
    }
}

pub fn init(home: &str) {
    *HOME.lock() = home.to_string();
    let home_path = PathBuf::from(home);
    let _ = std::fs::create_dir_all(&home_path);
    // meow-rs resolves Country.mmdb / geosite.dat from this directory.
    // Without it the loader falls back to $HOME/.config/meow, which on
    // HarmonyOS is outside the ClashBox sandbox files.
    meow_common::set_home_dir(home_path.clone());
    crate::hilog::install_tracing();
    crate::hilog::info(&format!("init home={home}"));
    prepare_geodata(&home_path);
    log_geodata_status(&home_path);
    crate::protect::install();
    let _ = runtime();
    let mut state = STATE.lock();
    if state.tunnel.is_none() {
        let resolver = Arc::new(meow_dns::Resolver::new_system(
            std::sync::Arc::new(meow_trie::DomainTrie::new()),
            true,
            false,
        ));
        state.tunnel = Some(Tunnel::new(resolver));
    }
    if state.test_url.is_empty() {
        state.test_url = "https://www.gstatic.com/generate_204".to_string();
    }
}

pub fn home() -> String {
    HOME.lock().clone()
}

pub fn tunnel() -> Option<Tunnel> {
    STATE.lock().tunnel.clone()
}

pub fn set_listener(on: bool) {
    STATE.lock().listener = on;
}

pub fn mark_started() {
    let mut state = STATE.lock();
    state.started_at_ms = Some(now_ms());
}

pub fn mark_stopped() {
    STATE.lock().started_at_ms = None;
}

pub fn runtime_ms() -> String {
    match STATE.lock().started_at_ms {
        Some(started) => started.to_string(),
        None => "clash服务未启动".to_string(),
    }
}

pub fn config_inited() -> &'static str {
    if STATE.lock().loaded {
        "true"
    } else {
        "false"
    }
}

pub fn set_option_state(raw: &str) -> Result<(), String> {
    #[derive(Deserialize)]
    struct Options {
        #[serde(rename = "tunIp")]
        tun_ip: Option<String>,
        ipv6: Option<bool>,
        #[serde(rename = "routeAddress")]
        route_address: Option<Vec<String>>,
        #[serde(rename = "accessControl")]
        access_control: Option<Access>,
        mtu: Option<i32>,
    }
    #[derive(Deserialize)]
    struct Access {
        mode: Option<String>,
        #[serde(rename = "acceptList")]
        accept_list: Option<Vec<String>>,
        #[serde(rename = "rejectList")]
        reject_list: Option<Vec<String>>,
    }
    let parsed: Options = serde_json::from_str(raw).map_err(|e| e.to_string())?;
    let mut state = STATE.lock();
    if let Some(ip) = parsed.tun_ip {
        state.vpn.tun_ip = ip;
    }
    if let Some(ipv6) = parsed.ipv6 {
        state.vpn.ipv6 = ipv6;
    }
    if let Some(routes) = parsed.route_address {
        state.vpn.route_address = routes;
    }
    if let Some(access) = parsed.access_control {
        state.vpn.access_mode = access.mode.unwrap_or_default();
        state.vpn.accept = access.accept_list.unwrap_or_default();
        state.vpn.reject = access.reject_list.unwrap_or_default();
    }
    if let Some(mtu) = parsed.mtu {
        state.vpn.mtu = mtu;
    }
    Ok(())
}

pub fn vpn_mtu() -> u16 {
    let mtu = STATE.lock().vpn.mtu;
    if mtu < 1280 {
        1400
    } else {
        mtu as u16
    }
}

pub fn vpn_options_json() -> String {
    let state = STATE.lock();
    let ipv4 = if state.vpn.tun_ip.is_empty() {
        "172.19.0.1/30".to_string()
    } else {
        state.vpn.tun_ip.clone()
    };
    let ipv6 = if state.vpn.ipv6 {
        "fdfe:dcba:9876::1/126"
    } else {
        ""
    };
    json!({
        "enable": state.vpn.enable,
        "port": 7890,
        "ipv4Address": ipv4,
        "ipv6Address": ipv6,
        "ipv6": state.vpn.ipv6,
        "accessControl": {
            "mode": state.vpn.access_mode,
            "acceptList": state.vpn.accept,
            "rejectList": state.vpn.reject,
            "isFilterSystemApp": false
        },
        "systemProxy": false,
        "allowBypass": false,
        "routeAddress": state.vpn.route_address,
        "bypassDomain": [],
        "dnsServerAddress": "172.19.0.2",
        "mtu": state.vpn.mtu
    })
    .to_string()
}

pub fn load_request(raw: &str) -> String {
    crate::hilog::info(&format!("load request bytes={}", raw.len()));
    match runtime().block_on(load_request_async(raw)) {
        Ok(()) => {
            crate::hilog::info("load ok");
            String::new()
        }
        Err(err) => {
            crate::hilog::error(&format!("load failed: {err}"));
            err
        }
    }
}

async fn load_request_async(raw: &str) -> Result<(), String> {
    let req: crate::config::LoadRequest =
        serde_json::from_str(raw).map_err(|e| format!("配置请求无效: {e}"))?;
    if let Some(url) = req.params.test_url.clone().filter(|u| !u.is_empty()) {
        STATE.lock().test_url = url;
    }
    if let Some(level) = req.config.get("log-level").and_then(Value::as_str) {
        crate::hilog::set_level(level);
    }
    let path = profile_path(&req.profile_id);
    crate::hilog::info(&format!(
        "load profile_id={} path={} exists={}",
        req.profile_id,
        path.display(),
        path.is_file()
    ));
    log_geodata_status(PathBuf::from(home()).as_path());
    let yaml = std::fs::read_to_string(&path).map_err(|e| format!("读取配置失败: {e}"))?;
    crate::hilog::info(&format!("load yaml bytes={}", yaml.len()));
    let patched = crate::config::patch_yaml(&yaml, &req)?;
    apply_yaml(&patched).await?;
    apply_selected(&req.params.selected_map).await;
    Ok(())
}

pub fn validate_file(path: &str) -> String {
    crate::hilog::info(&format!("validate path={path}"));
    let yaml = match std::fs::read_to_string(path) {
        Ok(text) => text,
        Err(err) => {
            let message = err.to_string();
            crate::hilog::error(&format!("validate read failed: {message}"));
            return message;
        }
    };
    let yaml = match crate::config::sanitize_dns_yaml(&yaml) {
        Ok(text) => text,
        Err(err) => {
            crate::hilog::error(&format!("validate sanitize failed: {err}"));
            return err;
        }
    };
    match runtime().block_on(meow_config::load_config_from_str(&yaml)) {
        Ok(_) => {
            crate::hilog::info("validate ok");
            String::new()
        }
        Err(err) => {
            let message = err.to_string();
            crate::hilog::error(&format!("validate failed: {message}"));
            message
        }
    }
}

async fn apply_yaml(yaml: &str) -> Result<(), String> {
    // GEOIP / GEOSITE / ASN rules resolve their databases from home. Normalise
    // legacy filenames on every load, not just at init, so a file restored or
    // downloaded after startup is still found by the rule parser.
    prepare_geodata(&PathBuf::from(home()));
    let prepared = crate::config::prepare_runtime_yaml(yaml)?;
    crate::hilog::info(&format!("apply yaml bytes={}", prepared.len()));
    let config = meow_config::load_config_from_str(&prepared)
        .await
        .map_err(|e| {
            let message = e.to_string();
            crate::hilog::error(&format!("apply failed: {message}"));
            message
        })?;
    // Mirror meow-app's config-load hook: health probes must honor the
    // profile's `unified-delay`, otherwise they measure dial + handshakes
    // instead of one warm round trip like mihomo.
    meow_proxy::health::set_unified_delay(config.raw.unified_delay.unwrap_or(false));
    let tunnel = {
        let mut state = STATE.lock();
        if state.tunnel.is_none() {
            state.tunnel = Some(Tunnel::new_with_slot(config.dns.resolver_slot.clone()));
        }
        state.tunnel.clone().expect("tunnel")
    };
    crate::hilog::info(&format!(
        "apply mode={} rules={} proxies={} dns={} ipv6={}",
        config.general.mode,
        config.rules.len(),
        config.proxies.len(),
        config.dns.resolver.mode(),
        config.general.ipv6
    ));
    tunnel.set_resolver(Arc::clone(&config.dns.resolver), config.dns.enabled);
    tunnel.set_mode(config.general.mode);
    tunnel.set_dns_outbound_cell(config.provider_dns_cell.clone());
    tunnel.set_selection_backing(Arc::clone(&config.selection));
    tunnel.update_routing(
        config.proxies,
        config.rules,
        config.sub_rules.into_iter().collect(),
        config.dialer_registry,
    );
    tunnel.spawn_background_tasks();
    if RECLAIM_GUARD.get().is_none() {
        let guard = crate::reclaimer().spawn_scavenger(
            Arc::downgrade(tunnel.statistics()),
            meow_app::memory_reclaim::ScavengerPolicy::default(),
        );
        if RECLAIM_GUARD.set(guard).is_ok() {
            crate::hilog::info("idle memory reclaim started");
        }
    }
    meow_common::set_host_resolver(Arc::new(ResolverHostHook::new(tunnel.resolver())));
    #[cfg(target_env = "ohos")]
    meow_common::set_bootstrap_host_resolver(Arc::new(ResolverHostHook::new(tunnel.resolver())));
    let mut state = STATE.lock();
    state.loaded = true;
    Ok(())
}

async fn apply_selected(selected: &HashMap<String, String>) {
    let Some(tunnel) = tunnel() else {
        return;
    };
    let proxies = tunnel.route_snapshot().proxies.clone();
    for (group, name) in selected {
        let Some(proxy) = proxies.get(group.as_str()) else {
            continue;
        };
        if let Some(selection) = proxy.selection() {
            if let Err(err) = selection.set(name).await {
                tracing::warn!("select {group} -> {name} failed: {err}");
            }
        }
    }
}

pub fn change_proxy(group: &str, name: &str) -> String {
    let Some(tunnel) = tunnel() else {
        return "内核未初始化".to_string();
    };
    let proxies = tunnel.route_snapshot().proxies.clone();
    let Some(proxy) = proxies.get(group) else {
        return "Not found group".to_string();
    };
    let Some(selection) = proxy.selection() else {
        return "Group is not selectable".to_string();
    };
    if name.is_empty() {
        selection.force_set(None);
        return String::new();
    }
    match runtime().block_on(selection.set(name)) {
        Ok(()) => String::new(),
        Err(err) => err.to_string(),
    }
}

pub fn proxies_json() -> String {
    let Some(tunnel) = tunnel() else {
        return "{}".to_string();
    };
    let snapshot = tunnel.route_snapshot();
    let mut out = Map::new();
    for (name, proxy) in snapshot.proxies.iter() {
        out.insert(name.to_string(), proxy_json(proxy));
        if let Some(members) = proxy.member_proxies() {
            for member in members {
                out.entry(member.name().to_string())
                    .or_insert_with(|| proxy_json(&member));
            }
        }
    }
    Value::Object(out).to_string()
}

fn proxy_json(proxy: &Arc<dyn Proxy>) -> Value {
    let history: Vec<Value> = proxy
        .delay_history()
        .into_iter()
        .map(|item| {
            json!({
                "time": rfc3339(item.time),
                "delay": item.delay
            })
        })
        .collect();
    let mut obj = json!({
        "name": proxy.name(),
        "type": proxy.adapter_type().to_string(),
        "udp": proxy.support_udp(),
        "history": history,
    });
    if let Some(members) = proxy.members() {
        obj["all"] = json!(members);
        obj["now"] = json!(proxy.current().unwrap_or_default());
    }
    obj
}

pub fn traffic_json(total: bool) -> String {
    let Some(tunnel) = tunnel() else {
        return json!({"up": 0, "down": 0}).to_string();
    };
    let stats = &tunnel.inner().stats;
    stats.sample_traffic();
    let (up_rate, down_rate, up_total, down_total) = stats.traffic_snapshot();
    if total {
        json!({"up": up_total, "down": down_total}).to_string()
    } else {
        json!({"up": up_rate, "down": down_rate}).to_string()
    }
}

pub fn delay_test(name: &str, timeout_ms: i64, test_url: &str) -> String {
    let url = if test_url.is_empty() {
        let stored = STATE.lock().test_url.clone();
        if stored.is_empty() {
            "https://www.gstatic.com/generate_204".to_string()
        } else {
            stored
        }
    } else {
        test_url.to_string()
    };
    let timeout = Duration::from_millis(timeout_ms.max(1) as u64);
    let Some(tunnel) = tunnel() else {
        return delay_json(name, -1, "内核未初始化");
    };
    let proxy = find_proxy(&tunnel, name);
    let Some(proxy) = proxy else {
        return delay_json(name, -1, "proxy not found");
    };
    match runtime().block_on(meow_proxy::health::url_test(
        proxy.as_ref(),
        &url,
        None,
        timeout,
    )) {
        Ok(0) => delay_json(name, -1, "delay is 0"),
        Ok(delay) => delay_json(name, delay as i32, ""),
        Err(err) => delay_json(name, -1, &format!("{err:?}")),
    }
}

pub fn delay_test_batch(raw: &str) -> String {
    #[derive(Deserialize)]
    struct Batch {
        #[serde(rename = "proxy-names")]
        proxy_names: Vec<String>,
        timeout: i64,
        #[serde(rename = "test-url")]
        test_url: Option<String>,
    }
    let Ok(batch) = serde_json::from_str::<Batch>(raw) else {
        return "[]".to_string();
    };
    let url = batch.test_url.unwrap_or_default();
    let mut results = Vec::new();
    for name in batch.proxy_names {
        let one = delay_test(&name, batch.timeout, &url);
        if let Ok(value) = serde_json::from_str::<Value>(&one) {
            results.push(value);
        }
    }
    Value::Array(results).to_string()
}

fn find_proxy(tunnel: &Tunnel, name: &str) -> Option<Arc<dyn Proxy>> {
    let snapshot = tunnel.route_snapshot();
    if let Some(proxy) = snapshot.proxies.get(name) {
        return Some(Arc::clone(proxy));
    }
    for proxy in snapshot.proxies.values() {
        if let Some(members) = proxy.member_proxies() {
            if let Some(found) = members.into_iter().find(|member| member.name() == name) {
                return Some(found);
            }
        }
    }
    None
}

fn delay_json(name: &str, value: i32, error: &str) -> String {
    let mut obj = json!({"name": name, "value": value});
    if !error.is_empty() {
        obj["error"] = json!(error);
    }
    obj.to_string()
}

pub fn close_connections() {
    if let Some(tunnel) = tunnel() {
        tunnel.inner().stats.close_all_connections();
        tunnel.close_all_udp_sessions();
    }
    clear_recent_connections();
}

pub fn close_connection(id: &str) {
    if let (Some(tunnel), Ok(uuid)) = (tunnel(), uuid::Uuid::parse_str(id)) {
        tunnel.inner().stats.close_connection(uuid);
    }
}

pub fn connections_json() -> String {
    let Some(tunnel) = tunnel() else {
        return empty_connections_json();
    };
    let stats = &tunnel.inner().stats;
    let (up, down) = stats.snapshot();
    let active = serde_json::to_value(stats.active_connections_view())
        .ok()
        .and_then(|v| match v {
            Value::Array(items) => Some(items),
            _ => None,
        })
        .unwrap_or_default();
    // The app polls the connection page every 9 seconds, so short-lived flows
    // would disappear before it sees them. Append recently closed flows too;
    // the page deduplicates by `id + start` and sorts by `start`.
    let mut seen = HashSet::new();
    let mut connections = Vec::with_capacity(active.len() + MAX_RECENT_CONNECTIONS);
    for entry in active {
        seen.insert(connection_key(&entry));
        connections.push(entry);
    }
    for entry in RECENT_CONNECTIONS.lock().iter().rev() {
        if seen.insert(connection_key(entry)) {
            connections.push(entry.clone());
        }
    }
    json!({
        "downloadTotal": down,
        "uploadTotal": up,
        "connections": connections,
        "memory": 0
    })
    .to_string()
}

fn connection_key(entry: &Value) -> String {
    format!(
        "{}{}",
        entry.get("id").and_then(Value::as_str).unwrap_or(""),
        entry.get("start").and_then(Value::as_str).unwrap_or("")
    )
}

fn empty_connections_json() -> String {
    json!({
        "downloadTotal": 0,
        "uploadTotal": 0,
        "connections": [],
        "memory": 0
    })
    .to_string()
}

/// Closed flows, newest last, capped like mihomo's request list.
const MAX_REQUESTS: usize = 1000;
const MAX_RECENT_CONNECTIONS: usize = 1000;

static REQUESTS: Mutex<VecDeque<Value>> = Mutex::new(VecDeque::new());
static RECENT_CONNECTIONS: Mutex<VecDeque<Value>> = Mutex::new(VecDeque::new());

fn push_capped(queue: &mut VecDeque<Value>, entry: Value, cap: usize) {
    if queue.len() >= cap {
        queue.pop_front();
    }
    queue.push_back(entry);
}

/// File a finished connection so both the request page and the connection
/// page can list it. The kernel only keeps live connections, so the TUN bridge
/// reports each flow as it ends.
pub fn remember_request(entry: Value) {
    {
        let mut requests = REQUESTS.lock();
        push_capped(&mut requests, entry.clone(), MAX_REQUESTS);
    }
    let mut recent = RECENT_CONNECTIONS.lock();
    push_capped(&mut recent, entry, MAX_RECENT_CONNECTIONS);
}

pub fn requests_json() -> String {
    Value::Array(REQUESTS.lock().iter().cloned().collect()).to_string()
}

pub fn clear_requests() {
    REQUESTS.lock().clear();
}

fn clear_recent_connections() {
    RECENT_CONNECTIONS.lock().clear();
}

/// Drop every flow of the previous VPN session: TCP connections, UDP NAT
/// sessions and the sockets they hold. Apps reuse source ports after the
/// VPN restarts, so a stale session keyed by the same address and port would
/// otherwise swallow the new flow's packets.
pub fn reset_flows() {
    if let Some(tunnel) = tunnel() {
        let tcp = tunnel.inner().stats.close_all_connections_counted();
        let udp = tunnel.close_all_udp_sessions();
        if tcp > 0 || udp > 0 {
            crate::hilog::info(&format!("reset flows tcp={tcp} udp={udp}"));
        }
    }
    clear_requests();
    clear_recent_connections();
}

pub fn providers_json() -> String {
    "[]".to_string()
}

pub fn update_system_dns(list: &str) {
    let mut servers = Vec::new();
    for part in list.split(|c| c == ',' || c == ';' || c == ' ') {
        let token = part.trim();
        if token.is_empty() {
            continue;
        }
        if let Ok(addr) = token.parse::<SocketAddr>() {
            servers.push(addr);
            continue;
        }
        if let Ok(ip) = token.parse::<IpAddr>() {
            servers.push(SocketAddr::new(ip, 53));
        }
    }
    if servers.is_empty() {
        // 读不到系统 DNS 时回到平台发现，避免继续使用上一张网的解析器。
        meow_dns::update_system_nameservers(None);
        crate::hilog::info("system dns cleared, fallback to platform discovery");
    } else {
        let rendered = servers
            .iter()
            .map(|server| server.to_string())
            .collect::<Vec<_>>()
            .join(",");
        meow_dns::update_system_nameservers(Some(servers));
        crate::hilog::info(&format!("system dns updated: {rendered}"));
    }
    if let Some(tunnel) = tunnel() {
        tunnel.resolver().clear_cache();
    }
}

pub fn force_gc() {
    crate::reclaimer().reclaim_current_thread_and_c_heap();
    let reclaimer = crate::reclaimer().clone();
    runtime().spawn(async move {
        reclaimer.sweep().await;
    });
}

fn profile_path(profile_id: &str) -> PathBuf {
    PathBuf::from(home()).join("profiles").join(format!("{profile_id}.yaml"))
}

/// ClashBox ships mihomo geodata names. meow-rs looks for Country.mmdb and
/// geosite.dat in the home directory, so copy the compatible files into place.
fn prepare_geodata(home: &std::path::Path) {
    ensure_geodata_file(home, "Country.mmdb", &["country.mmdb"]);
    ensure_geodata_file(home, "geosite.dat", &["GeoSite.dat"]);
    ensure_geodata_file(home, "GeoLite2-ASN.mmdb", &["ASN.mmdb"]);
}

fn log_geodata_status(home: &std::path::Path) {
    for name in [
        "Country.mmdb",
        "country.mmdb",
        "geoip.metadb",
        "geosite.dat",
        "GeoSite.dat",
        "ASN.mmdb",
        "GeoLite2-ASN.mmdb",
    ] {
        let path = home.join(name);
        match std::fs::metadata(&path) {
            Ok(meta) => crate::hilog::info(&format!(
                "geodata {name} exists size={} path={}",
                meta.len(),
                path.display()
            )),
            Err(_) => crate::hilog::warn(&format!("geodata {name} missing path={}", path.display())),
        }
    }
}

fn ensure_geodata_file(home: &std::path::Path, dest_name: &str, sources: &[&str]) {
    let dest = home.join(dest_name);
    if dest.is_file() {
        crate::hilog::info(&format!("geodata keep existing {dest_name}"));
        return;
    }
    for name in sources {
        let src = home.join(name);
        if src.is_file() {
            match std::fs::copy(&src, &dest) {
                Ok(bytes) => {
                    crate::hilog::info(&format!(
                        "geodata copied {name} -> {dest_name} bytes={bytes}"
                    ));
                    return;
                }
                Err(err) => crate::hilog::error(&format!(
                    "geodata copy {name} -> {dest_name} failed: {err}"
                )),
            }
        }
    }
    crate::hilog::warn(&format!("geodata {dest_name} still missing after prepare"));
}

pub fn now_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

fn rfc3339(time: SystemTime) -> String {
    let secs = time
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{secs}")
}

/// `time_ms` is when the line was produced, so that a slow observer still
/// shows the right time. The log page treats `time` as whole seconds, like
/// mihomo does.
pub fn log_line(level: &str, payload: &str, time_ms: u64) -> String {
    json!({
        "logLevel": level,
        "payload": payload,
        "time": time_ms / 1000
    })
    .to_string()
}
