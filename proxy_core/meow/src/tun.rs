//! Userspace TUN bridge: raw IP packets from the HarmonyOS VPN fd are
//! terminated by lwIP, then handed to the meow-rs tunnel. UDP/53 is answered
//! in process so the VPN DNS address does not depend on a loopback listener.

use crate::engine;
use crate::protect;
use futures::{SinkExt, StreamExt};
use lwip::NetStack;
use meow_common::{ConnType, Metadata, Network};
use meow_dns::DnsServer;
use meow_tunnel::statistics::ConnectionInfo;
use meow_tunnel::udp::UdpSession;
use meow_tunnel::Statistics;
use parking_lot::Mutex;
use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::os::unix::io::RawFd;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

#[path = "../meow-rs/crates/meow-listener/src/sniffer_quic.rs"]
mod sniffer_quic;
use tokio::io::unix::AsyncFd;
use tokio::io::{AsyncReadExt, Interest};
use tokio::sync::{mpsc, Notify, Semaphore};
use tokio::task::JoinHandle;

static ACTIVE: AtomicBool = AtomicBool::new(false);
static STOP: AtomicBool = AtomicBool::new(false);
static STOP_NOTIFY: Notify = Notify::const_new();
static TASK: Mutex<Option<JoinHandle<()>>> = Mutex::new(None);
static GENERATION: AtomicU64 = AtomicU64::new(0);
static OWNED_FD: Mutex<Option<RawFd>> = Mutex::new(None);
static LIFECYCLE: Mutex<()> = Mutex::new(());

type NatKey = (SocketAddr, SocketAddr);
type FlowKey = (SocketAddr, SocketAddr);

const FLOW_QUEUE: usize = 64;
const MAX_FLOWS: usize = 1024;
const QUIC_SNIFF_PACKETS: usize = 4;
const QUIC_SNIFF_TIMEOUT: Duration = Duration::from_millis(300);
const UDP_FLOW_IDLE: Duration = Duration::from_secs(60);
const STOP_WAIT: Duration = Duration::from_secs(2);

/// UDP dials that may run at the same time. Each one parks a runtime thread
/// until the VPN side has protected its socket, so an unbounded count of
/// concurrent dials (one per datagram of a burst) exhausts the process.
const MAX_CONCURRENT_UDP_DIALS: usize = 16;

static UDP_DIAL_PERMITS: OnceLock<Semaphore> = OnceLock::new();

fn udp_dial_permits() -> &'static Semaphore {
    UDP_DIAL_PERMITS.get_or_init(|| Semaphore::new(MAX_CONCURRENT_UDP_DIALS))
}

/// Per-flow gates for UDP dials, keyed by the flow the app sent from.
/// Datagrams of one flow are handled one at a time until the flow has a
/// session, so a burst dials once instead of once per datagram.
static FLOW_LOCKS: OnceLock<Mutex<HashMap<(IpAddr, SocketAddr), Arc<tokio::sync::Mutex<()>>>>> =
    OnceLock::new();

fn flow_locks(
) -> &'static Mutex<HashMap<(IpAddr, SocketAddr), Arc<tokio::sync::Mutex<()>>>> {
    FLOW_LOCKS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn flow_lock(key: (IpAddr, SocketAddr)) -> Arc<tokio::sync::Mutex<()>> {
    Arc::clone(flow_locks().lock().entry(key).or_default())
}

/// Forget a flow's gate once nobody waits for it.
fn release_flow_lock(key: (IpAddr, SocketAddr)) {
    let mut locks = flow_locks().lock();
    if locks.get(&key).is_some_and(|lock| Arc::strong_count(lock) == 1) {
        locks.remove(&key);
    }
}

pub fn start(fd: i32) -> Result<(), String> {
    if fd < 0 {
        return Err("invalid tun fd".into());
    }
    let _lifecycle = LIFECYCLE.lock();
    if ACTIVE.load(Ordering::SeqCst) || TASK.lock().is_some() {
        stop_locked();
    }
    // HarmonyOS destroy() closes the fd returned by VpnConnection.create.
    // Read a duplicate so this loop can close its own descriptor after the
    // reader has left the poll set.
    let owned = unsafe { libc::dup(fd) };
    if owned < 0 {
        return Err(format!("dup tun fd failed: {}", io::Error::last_os_error()));
    }
    if let Err(err) = set_nonblocking(owned) {
        unsafe { libc::close(owned) };
        return Err(err.to_string());
    }
    let generation = GENERATION.load(Ordering::SeqCst);
    STOP.store(false, Ordering::SeqCst);
    ACTIVE.store(true, Ordering::SeqCst);
    *OWNED_FD.lock() = Some(owned);
    crate::hilog::info(&format!("tun start fd={fd} owned={owned} gen={generation}"));
    // Nothing of the previous VPN session may outlive it: its sockets were
    // protected for an interface that no longer exists.
    engine::reset_flows();
    flow_locks().lock().clear();
    let handle = crate::runtime().spawn(async move {
        if let Err(err) = run(owned).await {
            crate::hilog::error(&format!("tun loop ended: {err}"));
        }
        if GENERATION.load(Ordering::SeqCst) == generation {
            ACTIVE.store(false, Ordering::SeqCst);
            protect::set_tun_active(false);
        }
    });
    *TASK.lock() = Some(handle);
    Ok(())
}

pub fn stop() {
    let _lifecycle = LIFECYCLE.lock();
    stop_locked();
}

fn stop_locked() {
    STOP.store(true, Ordering::SeqCst);
    STOP_NOTIFY.notify_waiters();
    // Invalidate the running task before it can clear a later session.
    GENERATION.fetch_add(1, Ordering::SeqCst);
    protect::set_tun_active(false);
    if let Some(mut handle) = TASK.lock().take() {
        let finished = crate::runtime().block_on(async {
            tokio::time::timeout(STOP_WAIT, &mut handle).await
        });
        if finished.is_err() {
            crate::hilog::warn("tun stop timed out, aborting loop");
            handle.abort();
            let _ = crate::runtime().block_on(handle);
        }
    }
    if let Some(owned) = OWNED_FD.lock().take() {
        unsafe { libc::close(owned) };
    }
    ACTIVE.store(false, Ordering::SeqCst);
    // Apps reuse their source ports once the VPN is back, so every session
    // keyed by the old ports has to go now.
    engine::reset_flows();
    flow_locks().lock().clear();
    engine::mark_stopped();
}

fn set_nonblocking(fd: RawFd) -> io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

async fn run(fd: RawFd) -> io::Result<()> {
    // VPN 接口 MTU 默认 1400。lwIP 若仍按 1500 协商 MSS，回包会超过 TUN MTU 被丢掉。
    let mtu = engine::vpn_mtu();
    crate::hilog::info(&format!("tun stack mtu={mtu}"));
    let (mut stack, mut tcp_listener, udp_socket) =
        NetStack::with_mtu(mtu).map_err(|e| io::Error::other(e.to_string()))?;
    let (udp_write, mut udp_read) = udp_socket.split();
    let (udp_reply_tx, mut udp_reply_rx) = mpsc::channel::<(Vec<u8>, SocketAddr, SocketAddr)>(256);
    let readers: Arc<Mutex<HashMap<NatKey, Arc<UdpSession>>>> = Arc::new(Mutex::new(HashMap::new()));
    let flows: Arc<Mutex<HashMap<FlowKey, mpsc::Sender<Vec<u8>>>>> =
        Arc::new(Mutex::new(HashMap::new()));
    let (ingress_tx, mut ingress_rx) = mpsc::channel::<Vec<u8>>(256);
    let (egress_tx, mut egress_rx) = mpsc::unbounded_channel::<Vec<u8>>();

    let egress_lwip = egress_tx.clone();
    let reply_tx_lwip = udp_reply_tx.clone();
    let readers_lwip = Arc::clone(&readers);
    let flows_lwip = Arc::clone(&flows);
    let lwip_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                pkt = ingress_rx.recv() => {
                    match pkt {
                        Some(frame) => {
                            if stack.send(frame).await.is_err() {
                                break;
                            }
                        }
                        None => break,
                    }
                }
                pkt = stack.next() => {
                    match pkt {
                        Some(Ok(frame)) => { let _ = egress_lwip.send(frame); }
                        Some(Err(_)) | None => break,
                    }
                }
                accepted = tcp_listener.next() => {
                    match accepted {
                        // lwIP accept yields (stream, client, original destination).
                        Some((mut stream, src, dst)) => {
                            crate::hilog::info(&format!("tun tcp {src} -> {dst}"));
                            tokio::spawn(async move {
                                dispatch_tcp(&mut stream, src, dst).await;
                            });
                        }
                        None => break,
                    }
                }
                udp = udp_read.next() => {
                    match udp {
                        Some((payload, src, dst)) => {
                            enqueue_udp(
                                payload,
                                src,
                                dst,
                                &flows_lwip,
                                reply_tx_lwip.clone(),
                                Arc::clone(&readers_lwip),
                            );
                        }
                        None => break,
                    }
                }
                reply = udp_reply_rx.recv() => {
                    match reply {
                        Some((payload, src, dst)) => {
                            let _ = udp_write.send_to(&payload, &src, &dst);
                        }
                        None => break,
                    }
                }
            }
        }
    });

    let writer = tokio::spawn(async move {
        while let Some(pkt) = egress_rx.recv().await {
            let n = unsafe { libc::write(fd, pkt.as_ptr() as *const libc::c_void, pkt.len()) };
            if n < 0 {
                crate::hilog::error(&format!("tun write failed bytes={}: {}", pkt.len(), io::Error::last_os_error()));
            }
        }
    });

    let reader_egress = egress_tx.clone();
    let reader = tokio::spawn(async move {
        let stopped = STOP_NOTIFY.notified();
        tokio::pin!(stopped);
        let tun = match unsafe { AsyncFd::register_with_interest(fd, Interest::READABLE) } {
            Ok(tun) => tun,
            Err(err) => {
                crate::hilog::error(&format!("tun poll failed: {err}"));
                return;
            }
        };
        let mut buf = vec![0u8; 65535];
        let mut logged_first_packet = false;
        loop {
            if STOP.load(Ordering::SeqCst) {
                break;
            }
            let mut ready = tokio::select! {
                _ = &mut stopped => break,
                ready = tun.readable() => match ready {
                    Ok(ready) => ready,
                    Err(_) => break,
                }
            };
            loop {
                let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
                if n <= 0 {
                    ready.clear_ready();
                    break;
                }
                let packet = buf[..n as usize].to_vec();
                if !logged_first_packet {
                    logged_first_packet = true;
                    let version = packet.first().map(|byte| byte >> 4).unwrap_or(0);
                    crate::hilog::info(&format!("tun first packet bytes={} ipv={version}", packet.len()));
                }
                if let Some(payload) = dns_query(&packet) {
                    let egress = reader_egress.clone();
                    tokio::spawn(async move {
                        answer_dns(packet, payload, egress).await;
                    });
                    continue;
                }
                if ingress_tx.send(packet).await.is_err() {
                    return;
                }
            }
        }
    });

    let _ = reader.await;
    drop(udp_reply_tx);
    lwip_task.abort();
    writer.abort();
    Ok(())
}

async fn dispatch_tcp(stream: &mut lwip::TcpStream, src: SocketAddr, dst: SocketAddr) {
    let Some(tunnel) = engine::tunnel() else {
        crate::hilog::warn("tun tcp dropped: tunnel is not ready");
        return;
    };
    // Official TUN reads the client's first bytes before dialing, then
    // replays them upstream. Real destination IPs are not fake-ip, so
    // handle_tcp_stream skips its own sniff and domain rules never see SNI.
    let mut prefix = match read_first_payload(stream).await {
        Ok(prefix) => prefix,
        Err(err) => {
            crate::hilog::warn(&format!("tun tcp {src} -> {dst} closed before payload: {err}"));
            return;
        }
    };
    // TUN capture needs ConnType::Tun so DNS reverse mapping can recover the hostname.
    let mut metadata = Metadata {
        network: Network::Tcp,
        conn_type: ConnType::Tun,
        src_ip: Some(src.ip()),
        src_port: src.port(),
        dst_ip: Some(dst.ip()),
        dst_port: dst.port(),
        ..Default::default()
    };
    tunnel.inner().prefill_inbound_host(&mut metadata);
    if metadata.sniff_host.is_empty() {
        if let Some(name) = meow_common::sniffer::sniff_tls(&prefix)
            .or_else(|| meow_common::sniffer::sniff_http(&prefix))
        {
            metadata.sniff_host = name;
        }
    }
    crate::hilog::info(&format!(
        "tun route {src} -> {dst} host={} sniff={} prefix={}",
        metadata.host,
        metadata.sniff_host,
        prefix.len()
    ));
    let inner = tunnel.inner();
    // The kernel drops a connection from its table as soon as it ends, and
    // offers no close hook. A watcher looks the flow up while it lives; when
    // the relay returns, the entry it found is filed as a finished request.
    let tracked: Arc<OnceLock<ConnectionInfo>> = Arc::new(OnceLock::new());
    let watcher = tokio::spawn(watch_tracked(
        Arc::clone(&inner.stats),
        src.ip(),
        src.port(),
        Arc::clone(&tracked),
    ));
    meow_tunnel::tcp::handle_tcp_stream(inner, stream, metadata, &mut prefix).await;
    watcher.abort();
    file_request(tracked.get().cloned());
}

/// Look up the flow's record in the live connection table. The kernel only
/// registers a connection once its routing has been decided, so the first
/// polls may come too early.
async fn watch_tracked(
    stats: Arc<Statistics>,
    ip: IpAddr,
    port: u16,
    slot: Arc<OnceLock<ConnectionInfo>>,
) {
    // Poll tightly at first to catch short-lived flows before they leave the
    // live table, then back off while a dial may still be in progress.
    let mut step = 0usize;
    loop {
        tokio::time::sleep(if step < 10 {
            Duration::from_millis(10)
        } else {
            Duration::from_millis(100)
        })
        .await;
        if let Some(info) = stats
            .active_connections()
            .into_iter()
            .find(|info| info.metadata.src_ip == Some(ip) && info.metadata.src_port == port)
        {
            if slot.set(info).is_ok() {
                return;
            }
        }
        step += 1;
        if step >= 110 {
            return;
        }
    }
}

fn file_request(info: Option<ConnectionInfo>) {
    let Some(info) = info else {
        return;
    };
    match serde_json::to_value(&info) {
        Ok(entry) => engine::remember_request(entry),
        Err(err) => crate::hilog::warn(&format!("request record failed: {err}")),
    }
}

async fn read_first_payload(stream: &mut lwip::TcpStream) -> io::Result<Vec<u8>> {
    let mut buf = vec![0u8; 8192];
    match tokio::time::timeout(Duration::from_millis(200), stream.read(&mut buf)).await {
        Ok(Ok(0)) => Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "peer closed before sending payload",
        )),
        Ok(Ok(n)) => {
            buf.truncate(n);
            Ok(buf)
        }
        Ok(Err(err)) => Err(err),
        Err(_) => Ok(Vec::new()),
    }
}

fn enqueue_udp(
    payload: Vec<u8>,
    src: SocketAddr,
    dst: SocketAddr,
    flows: &Arc<Mutex<HashMap<FlowKey, mpsc::Sender<Vec<u8>>>>>,
    reply_tx: mpsc::Sender<(Vec<u8>, SocketAddr, SocketAddr)>,
    readers: Arc<Mutex<HashMap<NatKey, Arc<UdpSession>>>>,
) {
    let key = (src, dst);
    let mut map = flows.lock();
    if let Some(tx) = map.get(&key) {
        if !tx.is_closed() {
            // A full queue drops the datagram. UDP clients retry.
            let _ = tx.try_send(payload);
            return;
        }
        map.remove(&key);
    }
    if map.len() >= MAX_FLOWS {
        crate::hilog::warn(&format!("tun udp flow table full, drop {src} -> {dst}"));
        return;
    }
    let (tx, rx) = mpsc::channel(FLOW_QUEUE);
    let _ = tx.try_send(payload);
    map.insert(key, tx);
    drop(map);
    let flows = Arc::clone(flows);
    tokio::spawn(async move {
        run_udp_flow(src, dst, rx, reply_tx, readers).await;
        let mut map = flows.lock();
        if map.get(&key).is_some_and(|tx| tx.is_closed()) {
            map.remove(&key);
        }
    });
}

async fn run_udp_flow(
    src: SocketAddr,
    dst: SocketAddr,
    mut rx: mpsc::Receiver<Vec<u8>>,
    reply_tx: mpsc::Sender<(Vec<u8>, SocketAddr, SocketAddr)>,
    readers: Arc<Mutex<HashMap<NatKey, Arc<UdpSession>>>>,
) {
    let Some(first) = rx.recv().await else {
        return;
    };
    let mut pending = vec![first];
    let mut sniff_host = String::new();
    if udp_host_missing(src, dst) && dst.port() == 443 {
        sniff_host = sniff_quic(&mut pending, &mut rx).await;
    }
    crate::hilog::info(&format!(
        "tun udp {src} -> {dst} sniff={sniff_host} held={}",
        pending.len()
    ));
    for payload in pending {
        dispatch_udp(
            payload,
            src,
            dst,
            &sniff_host,
            reply_tx.clone(),
            Arc::clone(&readers),
        )
        .await;
    }
    loop {
        match tokio::time::timeout(UDP_FLOW_IDLE, rx.recv()).await {
            Ok(Some(payload)) => {
                dispatch_udp(
                    payload,
                    src,
                    dst,
                    &sniff_host,
                    reply_tx.clone(),
                    Arc::clone(&readers),
                )
                .await;
            }
            _ => break,
        }
    }
}

fn udp_host_missing(src: SocketAddr, dst: SocketAddr) -> bool {
    let Some(tunnel) = engine::tunnel() else {
        return false;
    };
    let mut metadata = udp_metadata(src, dst, "");
    if matches!(
        tunnel.inner().pre_handle_metadata(&mut metadata),
        meow_tunnel::PreHandleVerdict::Drop
    ) {
        return false;
    }
    metadata.host.is_empty() && metadata.sniff_host.is_empty()
}

async fn sniff_quic(pending: &mut Vec<Vec<u8>>, rx: &mut mpsc::Receiver<Vec<u8>>) -> String {
    let mut quic = sniffer_quic::QuicSniffer::default();
    let deadline = tokio::time::Instant::now() + QUIC_SNIFF_TIMEOUT;
    loop {
        let Some(last) = pending.last() else {
            return String::new();
        };
        match quic.feed(last) {
            sniffer_quic::QuicSniffStep::Name(name) => return name.to_string(),
            sniffer_quic::QuicSniffStep::Done => return String::new(),
            sniffer_quic::QuicSniffStep::More => {}
        }
        if pending.len() >= QUIC_SNIFF_PACKETS {
            return String::new();
        }
        match tokio::time::timeout_at(deadline, rx.recv()).await {
            Ok(Some(payload)) => pending.push(payload),
            _ => return String::new(),
        }
    }
}

fn udp_metadata(src: SocketAddr, dst: SocketAddr, sniff_host: &str) -> Metadata {
    Metadata {
        network: Network::Udp,
        conn_type: ConnType::Tun,
        src_ip: Some(src.ip()),
        src_port: src.port(),
        dst_ip: Some(dst.ip()),
        dst_port: dst.port(),
        sniff_host: sniff_host.into(),
        ..Default::default()
    }
}

async fn dispatch_udp(
    payload: Vec<u8>,
    src: SocketAddr,
    dst: SocketAddr,
    sniff_host: &str,
    reply_tx: mpsc::Sender<(Vec<u8>, SocketAddr, SocketAddr)>,
    readers: Arc<Mutex<HashMap<NatKey, Arc<UdpSession>>>>,
) {
    let Some(tunnel) = engine::tunnel() else {
        return;
    };
    let inner = tunnel.inner();
    let mut metadata = udp_metadata(src, dst, sniff_host);
    if matches!(
        inner.pre_handle_metadata(&mut metadata),
        meow_tunnel::PreHandleVerdict::Drop
    ) {
        return;
    }
    inner.pre_resolve(&mut metadata).await;
    let Some(resolved) = metadata.dst_ip else {
        return;
    };
    let key = (src, SocketAddr::new(resolved, metadata.dst_port));
    // Datagrams of one flow are already serialized by run_udp_flow. The gate
    // still covers a restart that recreates the same flow key, and the permit
    // caps concurrent dials across flows so protect waits cannot exhaust the
    // runtime.
    let gate_key = (src.ip(), dst);
    let gate = if inner.nat_table.get(&key).is_none() {
        Some(flow_lock(gate_key).lock_owned().await)
    } else {
        None
    };
    let permit = if inner.nat_table.get(&key).is_none() {
        Some(udp_dial_permits().acquire().await)
    } else {
        None
    };
    meow_tunnel::udp::handle_udp(inner, &payload, src, metadata).await;
    drop(permit);
    drop(gate);
    release_flow_lock(gate_key);
    let Some(session) = inner.nat_table.get(&key).map(|entry| Arc::clone(entry.value())) else {
        return;
    };
    {
        let mut map = readers.lock();
        if map
            .get(&key)
            .is_some_and(|served| Arc::ptr_eq(served, &session))
        {
            return;
        }
        map.insert(key, Arc::clone(&session));
    }
    let readers_done = Arc::clone(&readers);
    let stats = Arc::clone(&inner.stats);
    tokio::spawn(async move {
        // The session's record is filed as a finished request once the
        // session closes; see `dispatch_tcp`.
        let tracked: Arc<OnceLock<ConnectionInfo>> = Arc::new(OnceLock::new());
        let found = stats.active_connections().into_iter().find(|info| {
            info.metadata.network == Network::Udp
                && info.metadata.src_ip == Some(src.ip())
                && info.metadata.src_port == src.port()
        });
        let mut watcher = None;
        match found {
            Some(info) => {
                let _ = tracked.set(info);
            }
            None => {
                watcher = Some(tokio::spawn(watch_tracked(
                    stats,
                    src.ip(),
                    src.port(),
                    Arc::clone(&tracked),
                )));
            }
        }
        let mut buf = vec![0u8; 65535];
        while let Ok((n, _)) = session.conn.read_packet(&mut buf).await {
            session.touch();
            if reply_tx
                .send((buf[..n].to_vec(), dst, src))
                .await
                .is_err()
            {
                break;
            }
        }
        if let Some(watcher) = watcher {
            watcher.abort();
        }
        file_request(tracked.get().cloned());
        readers_done.lock().remove(&key);
    });
}

fn dns_query(packet: &[u8]) -> Option<Vec<u8>> {
    let (header_len, proto) = ip_header(packet)?;
    if proto != 17 || packet.len() < header_len + 8 {
        return None;
    }
    let dst_port = u16::from_be_bytes([packet[header_len + 2], packet[header_len + 3]]);
    if dst_port != 53 {
        return None;
    }
    Some(packet[header_len + 8..].to_vec())
}

async fn answer_dns(
    request: Vec<u8>,
    payload: Vec<u8>,
    egress: mpsc::UnboundedSender<Vec<u8>>,
) {
    let Some(tunnel) = engine::tunnel() else {
        return;
    };
    let name = dns_qname(&payload).unwrap_or_else(|| "?".to_string());
    let Ok(answer) = DnsServer::handle_query(&payload, &tunnel.resolver()).await else {
        crate::hilog::warn(&format!("tun dns query failed name={name}"));
        return;
    };
    crate::hilog::info(&format!(
        "tun dns name={name} query={} answer={}",
        payload.len(),
        answer.len()
    ));
    if let Some(reply) = udp_reply(&request, &answer) {
        let _ = egress.send(reply);
    } else {
        crate::hilog::warn(&format!("tun dns reply build failed name={name}"));
    }
}

fn dns_qname(payload: &[u8]) -> Option<String> {
    if payload.len() < 13 {
        return None;
    }
    let mut index = 12;
    let mut labels = Vec::new();
    while index < payload.len() {
        let len = payload[index] as usize;
        index += 1;
        if len == 0 {
            break;
        }
        if len > 63 || index + len > payload.len() {
            return None;
        }
        labels.push(String::from_utf8_lossy(&payload[index..index + len]).into_owned());
        index += len;
    }
    if labels.is_empty() {
        None
    } else {
        Some(labels.join("."))
    }
}

fn ip_header(packet: &[u8]) -> Option<(usize, u8)> {
    if packet.is_empty() {
        return None;
    }
    match packet[0] >> 4 {
        4 => {
            if packet.len() < 20 {
                return None;
            }
            let ihl = ((packet[0] & 0x0f) as usize) * 4;
            if packet.len() < ihl {
                return None;
            }
            Some((ihl, packet[9]))
        }
        6 => {
            if packet.len() < 40 {
                return None;
            }
            Some((40, packet[6]))
        }
        _ => None,
    }
}

fn udp_reply(request: &[u8], payload: &[u8]) -> Option<Vec<u8>> {
    let (header_len, proto) = ip_header(request)?;
    if proto != 17 || request.len() < header_len + 8 {
        return None;
    }
    let mut reply = Vec::with_capacity(header_len + 8 + payload.len());
    reply.extend_from_slice(&request[..header_len + 8]);
    reply.extend_from_slice(payload);
    match request[0] >> 4 {
        4 => {
            reply[12..16].copy_from_slice(&request[16..20]);
            reply[16..20].copy_from_slice(&request[12..16]);
            let total = (header_len + 8 + payload.len()) as u16;
            reply[2..4].copy_from_slice(&total.to_be_bytes());
            reply[10] = 0;
            reply[11] = 0;
            let checksum = ipv4_checksum(&reply[..header_len]);
            reply[10..12].copy_from_slice(&checksum.to_be_bytes());
        }
        6 => {
            let mut src = [0u8; 16];
            let mut dst = [0u8; 16];
            src.copy_from_slice(&request[8..24]);
            dst.copy_from_slice(&request[24..40]);
            reply[8..24].copy_from_slice(&dst);
            reply[24..40].copy_from_slice(&src);
            let plen = (8 + payload.len()) as u16;
            reply[4..6].copy_from_slice(&plen.to_be_bytes());
        }
        _ => return None,
    }
    let src_port = [reply[header_len], reply[header_len + 1]];
    let dst_port = [reply[header_len + 2], reply[header_len + 3]];
    reply[header_len..header_len + 2].copy_from_slice(&dst_port);
    reply[header_len + 2..header_len + 4].copy_from_slice(&src_port);
    let udp_len = (8 + payload.len()) as u16;
    reply[header_len + 4..header_len + 6].copy_from_slice(&udp_len.to_be_bytes());
    reply[header_len + 6] = 0;
    reply[header_len + 7] = 0;
    if request[0] >> 4 == 6 {
        let checksum = udp6_checksum(&reply, header_len);
        reply[header_len + 6..header_len + 8].copy_from_slice(&checksum.to_be_bytes());
    }
    Some(reply)
}

fn ipv4_checksum(header: &[u8]) -> u16 {
    let mut sum = 0u32;
    let mut i = 0;
    while i + 1 < header.len() {
        sum += u16::from_be_bytes([header[i], header[i + 1]]) as u32;
        i += 2;
    }
    while sum > 0xffff {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn udp6_checksum(packet: &[u8], header_len: usize) -> u16 {
    let udp = &packet[header_len..];
    let mut sum = 0u32;
    for chunk in packet[8..40].chunks(2) {
        sum += u16::from_be_bytes([chunk[0], chunk[1]]) as u32;
    }
    sum += udp.len() as u32;
    sum += 17;
    let mut i = 0;
    while i + 1 < udp.len() {
        sum += u16::from_be_bytes([udp[i], udp[i + 1]]) as u32;
        i += 2;
    }
    if i < udp.len() {
        sum += (udp[i] as u32) << 8;
    }
    while sum > 0xffff {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    let out = !(sum as u16);
    if out == 0 {
        0xffff
    } else {
        out
    }
}
