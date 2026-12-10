//! Pure-Rust Sans-IO WebRTC (`str0m`) P2P data-plane upgrade for OpenUU Hosts.
//!
//! Architecture (Scheme B — `iroh` signaling & fallback + WebRTC P2P direct media):
//! 1. Browser connects to Host via `iroh` WASM over the existing `iroh-relay` (zero new servers)
//!    and completes normal TLS 1.3 + Ed25519 + PIN `Hello` authentication.
//! 2. Inside that already-authenticated control channel, Browser sends `WebRtcSignal(OFFER)`.
//! 3. Host spawns a [`WebRtcHostBridge`] here, binds local LAN IPv4 / Global IPv6 / Loopback UDP
//!    sockets, probes STUN `srflx` on the primary IPv4 socket, answers with `WebRtcSignal(ANSWER)`,
//!    and runs the `str0m` ICE + DTLS + SCTP event loop.
//! 4. Once DataChannels `"openuu-ctrl"` and `"openuu-media"` open, [`PeerSession`] upgrades
//!    video/audio/control traffic to direct WebRTC UDP P2P (0 bytes on `iroh-relay`).
//! 5. If ICE fails (e.g. double Symmetric NAT4) or disconnects, [`PeerSession`] seamlessly falls
//!    back to the existing `iroh` QUIC streams without needing Coturn/TURN.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};
use rand::RngCore;
use str0m::change::SdpOffer;
use str0m::channel::ChannelId;
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc, RtcConfig};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

use crate::error::{OpenUUError, Result};
use crate::protocol::{
    decode_control_payload, encode_control, pb, AUDIO_FLAG_CONFIG, MAX_CONTROL_FRAME_LEN,
    MAX_VIDEO_FRAME_LEN, VIDEO_FLAG_KEYFRAME,
};
use crate::wan::{
    build_stun_binding_request, is_lan_or_private_ip, is_unusable_direct_ip, local_private_ipv4s,
    parse_stun_binding_response, LinkMode, LinkTelemetry,
};

pub const DC_LABEL_CONTROL: &str = "openuu-ctrl";
pub const DC_LABEL_MEDIA: &str = "openuu-media";

pub const DC_KIND_CONTROL: u8 = 0x00;
pub const DC_KIND_VIDEO: u8 = 0x01;
pub const DC_KIND_AUDIO: u8 = 0x02;

/// 9-byte chunk header: [kind(1)][msg_id(4)][chunk_idx(2)][chunk_total(2)]
pub const DC_CHUNK_HEADER_LEN: usize = 9;
/// Safe cross-browser SCTP chunk payload size (well below Safari/Firefox/Chrome 16-64 KiB limits).
pub const DC_MAX_CHUNK_PAYLOAD: usize = 15_000;
/// Backpressure threshold on `"openuu-media"` before shedding non-keyframe video frames.
/// Sized at 1 MiB so high-resolution 2K/Retina Full Desktop keyframes don't trip false shedding on LAN.
const MEDIA_BACKPRESSURE_DROP_BYTES: usize = 1024 * 1024;
const SCTP_MAX_BUFFERED_BYTES: usize = 4 * 1024 * 1024;
/// Minimum interval between automatic internal `RequestKeyframe` recoveries per window.
const KEYFRAME_RECOVERY_INTERVAL: Duration = Duration::from_millis(350);

const WEBRTC_STUN_SERVERS: &[&str] = &[
    "stun.miwifi.com:3478",
    "stun.qq.com:3478",
    "stun.cloudflare.com:3478",
];

/// Outgoing message queued for transmission over a WebRTC DataChannel.
#[derive(Debug, Clone)]
enum BridgeCommand {
    RemoteIceCandidate(String),
    SendControl(Bytes),
    SendMedia { kind: u8, payload: Bytes },
    Shutdown,
}

/// Shared runtime handle held by [`crate::transport::PeerSession`] to route traffic over an active
/// WebRTC P2P connection and report live telemetry.
#[derive(Clone)]
pub struct WebRtcBridgeHandle {
    cmd_tx: mpsc::Sender<BridgeCommand>,
    host_ctrl_out_tx: mpsc::Sender<pb::ControlEnvelope>,
    media_ready: Arc<AtomicBool>,
    ctrl_ready: Arc<AtomicBool>,
    alive: Arc<AtomicBool>,
    rtt_ms: Arc<AtomicU32>,
    remote_peer_addr: Arc<Mutex<Option<SocketAddr>>>,
    dropped_pframe_windows: Arc<Mutex<HashMap<u32, Instant>>>,
    last_kf_request: Arc<Mutex<HashMap<u32, Instant>>>,
}

fn trigger_host_keyframe_recovery(
    host_ctrl_out_tx: &mpsc::Sender<pb::ControlEnvelope>,
    last_kf_request: &Mutex<HashMap<u32, Instant>>,
    win_id: u32,
) {
    let now = Instant::now();
    if let Ok(mut map) = last_kf_request.lock() {
        if let Some(prev) = map.get(&win_id) {
            if now.duration_since(*prev) < KEYFRAME_RECOVERY_INTERVAL {
                return;
            }
        }
        map.insert(win_id, now);
    }
    let env = pb::ControlEnvelope {
        seq: 0,
        payload: Some(pb::control_envelope::Payload::RequestKeyframe(
            pb::RequestKeyframe { window_id: win_id },
        )),
    };
    let _ = host_ctrl_out_tx.try_send(env);
}

impl WebRtcBridgeHandle {
    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire)
    }

    pub fn is_media_ready(&self) -> bool {
        self.alive.load(Ordering::Acquire) && self.media_ready.load(Ordering::Acquire)
    }

    pub fn is_control_ready(&self) -> bool {
        self.alive.load(Ordering::Acquire) && self.ctrl_ready.load(Ordering::Acquire)
    }

    pub fn add_remote_ice_candidate(&self, candidate_sdp: String) {
        let _ = self
            .cmd_tx
            .try_send(BridgeCommand::RemoteIceCandidate(candidate_sdp));
    }

    /// Try to send an already-encoded Protobuf `ControlEnvelope` (without the 4-byte QUIC length prefix)
    /// over `"openuu-ctrl"`. Returns `true` if accepted by the WebRTC control queue.
    pub fn try_send_control_payload(&self, protobuf_bytes: Bytes) -> bool {
        if !self.is_control_ready() {
            return false;
        }
        self.cmd_tx
            .try_send(BridgeCommand::SendControl(protobuf_bytes))
            .is_ok()
    }

    /// Try to send an encoded `VideoFrame` (`DC_KIND_VIDEO`) or `AudioFrame` (`DC_KIND_AUDIO`)
    /// over `"openuu-media"`. Applies congestion-aware P-frame shedding on queue pressure.
    pub fn try_send_media(&self, kind: u8, encoded_frame: Bytes) -> bool {
        if !self.is_media_ready() {
            return false;
        }
        if kind == DC_KIND_VIDEO && encoded_frame.len() >= 7 {
            let is_idr = (encoded_frame[1] & VIDEO_FLAG_KEYFRAME) != 0;
            let win_id = u32::from_be_bytes([
                encoded_frame[3],
                encoded_frame[4],
                encoded_frame[5],
                encoded_frame[6],
            ]);
            if is_idr {
                if let Ok(mut map) = self.dropped_pframe_windows.lock() {
                    map.remove(&win_id);
                }
            } else if let Ok(map) = self.dropped_pframe_windows.lock() {
                if map.contains_key(&win_id) {
                    drop(map);
                    // Keep nudging Host encoder for an IDR recovery frame so the window never freezes!
                    trigger_host_keyframe_recovery(
                        &self.host_ctrl_out_tx,
                        &self.last_kf_request,
                        win_id,
                    );
                    return true; // Intentionally shed P-frame until next IDR
                }
            }
            match self.cmd_tx.try_send(BridgeCommand::SendMedia {
                kind,
                payload: encoded_frame,
            }) {
                Ok(()) => true,
                Err(_) => {
                    if is_idr {
                        if let Ok(mut map) = self.dropped_pframe_windows.lock() {
                            map.insert(win_id, Instant::now());
                        }
                        false
                    } else {
                        if let Ok(mut map) = self.dropped_pframe_windows.lock() {
                            map.insert(win_id, Instant::now());
                        }
                        trigger_host_keyframe_recovery(
                            &self.host_ctrl_out_tx,
                            &self.last_kf_request,
                            win_id,
                        );
                        true
                    }
                }
            }
        } else {
            let _ = self.cmd_tx.try_send(BridgeCommand::SendMedia {
                kind,
                payload: encoded_frame,
            });
            true
        }
    }

    pub fn link_telemetry(&self) -> Option<LinkTelemetry> {
        if !self.is_media_ready() && !self.is_control_ready() {
            return None;
        }
        let remote = self
            .remote_peer_addr
            .lock()
            .ok()
            .and_then(|g| *g);
        let (mode, remote_addr) = match remote {
            Some(sa) => {
                let m = if is_lan_or_private_ip(sa.ip()) {
                    LinkMode::Lan
                } else {
                    LinkMode::WanDirect
                };
                (m, format!("webrtc://{sa}"))
            }
            None => (LinkMode::WanDirect, "webrtc://p2p".to_string()),
        };
        Some(LinkTelemetry {
            mode,
            rtt_ms: self.rtt_ms.load(Ordering::Relaxed),
            remote_addr,
        })
    }

    pub fn shutdown(&self) {
        self.alive.store(false, Ordering::Release);
        self.media_ready.store(false, Ordering::Release);
        self.ctrl_ready.store(false, Ordering::Release);
        let _ = self.cmd_tx.try_send(BridgeCommand::Shutdown);
    }
}

/// Split an arbitrary binary payload into 9-byte-header DataChannel chunks (`<= 15_000` bytes each).
pub fn chunk_dc_message(kind: u8, msg_id: u32, payload: &[u8]) -> Vec<Bytes> {
    if payload.is_empty() {
        let mut buf = BytesMut::with_capacity(DC_CHUNK_HEADER_LEN);
        buf.put_u8(kind);
        buf.put_u32(msg_id);
        buf.put_u16(0);
        buf.put_u16(1);
        return vec![buf.freeze()];
    }
    let total_chunks = payload.len().div_ceil(DC_MAX_CHUNK_PAYLOAD);
    let total_u16 = total_chunks.min(u16::MAX as usize) as u16;
    let mut out = Vec::with_capacity(total_chunks);
    for (idx, slice) in payload.chunks(DC_MAX_CHUNK_PAYLOAD).enumerate() {
        if idx >= u16::MAX as usize {
            break;
        }
        let mut buf = BytesMut::with_capacity(DC_CHUNK_HEADER_LEN + slice.len());
        buf.put_u8(kind);
        buf.put_u32(msg_id);
        buf.put_u16(idx as u16);
        buf.put_u16(total_u16);
        buf.put_slice(slice);
        out.push(buf.freeze());
    }
    out
}

struct PartialMessage {
    kind: u8,
    total: u16,
    received: u16,
    parts: Vec<Option<Vec<u8>>>,
    total_bytes: usize,
    created_at: Instant,
}

/// Reassembles 9-byte-header DataChannel chunks into full `(kind, payload)` messages.
#[derive(Default)]
pub struct ChunkReassembler {
    pending: HashMap<(u8, u32), PartialMessage>,
}

impl ChunkReassembler {
    pub fn push(&mut self, chunk: &[u8]) -> Option<(u8, Vec<u8>)> {
        if chunk.len() < DC_CHUNK_HEADER_LEN {
            return None;
        }
        let kind = chunk[0];
        let msg_id = u32::from_be_bytes([chunk[1], chunk[2], chunk[3], chunk[4]]);
        let idx = u16::from_be_bytes([chunk[5], chunk[6]]);
        let total = u16::from_be_bytes([chunk[7], chunk[8]]);
        if total == 0 || idx >= total {
            return None;
        }
        let body = &chunk[DC_CHUNK_HEADER_LEN..];
        if total == 1 {
            return Some((kind, body.to_vec()));
        }

        // Prevent unbounded memory growth from abandoned partial frames
        if self.pending.len() > 64 {
            let now = Instant::now();
            self.pending
                .retain(|_, v| now.duration_since(v.created_at) < Duration::from_secs(8));
        }

        let key = (kind, msg_id);
        let max_bytes = match kind {
            DC_KIND_CONTROL => MAX_CONTROL_FRAME_LEN,
            DC_KIND_VIDEO => MAX_VIDEO_FRAME_LEN,
            _ => 256 * 1024,
        };

        let entry = self.pending.entry(key).or_insert_with(|| PartialMessage {
            kind,
            total,
            received: 0,
            parts: vec![None; total as usize],
            total_bytes: 0,
            created_at: Instant::now(),
        });

        if entry.total != total {
            self.pending.remove(&key);
            return None;
        }

        if entry.parts[idx as usize].is_none() {
            if entry.total_bytes.saturating_add(body.len()) > max_bytes {
                self.pending.remove(&key);
                return None;
            }
            entry.total_bytes += body.len();
            entry.parts[idx as usize] = Some(body.to_vec());
            entry.received += 1;
        }

        if entry.received == entry.total {
            if let Some(done) = self.pending.remove(&key) {
                let mut assembled = Vec::with_capacity(done.total_bytes);
                for part in done.parts {
                    if let Some(p) = part {
                        assembled.extend_from_slice(&p);
                    }
                }
                return Some((done.kind, assembled));
            }
        }
        None
    }
}

/// Discovers usable local Global Unicast IPv6 addresses without transmitting any packets,
/// combining a routing-table probe with OS interface enumeration (resilient to TUN proxies).
fn local_global_ipv6s() -> Vec<Ipv6Addr> {
    let mut out = Vec::new();
    for target in ["[2400:3200::1]:53", "[2606:4700:4700::1111]:53"] {
        if let Ok(sock) = std::net::UdpSocket::bind("[::]:0") {
            if sock.connect(target).is_ok() {
                if let Ok(SocketAddr::V6(local)) = sock.local_addr() {
                    let ip = *local.ip();
                    if !is_unusable_direct_ip(IpAddr::V6(ip))
                        && !ip.is_loopback()
                        && !out.contains(&ip)
                    {
                        out.push(ip);
                    }
                }
            }
        }
    }
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            if let IpAddr::V6(ip) = iface.ip() {
                if !is_unusable_direct_ip(IpAddr::V6(ip))
                    && !ip.is_loopback()
                    && !ip.is_unicast_link_local()
                    && !out.contains(&ip)
                {
                    out.push(ip);
                }
            }
        }
    }
    out
}

/// Fast RFC 5389 STUN probe directly on an already-bound IPv4 UDP socket so `str0m` can advertise
/// a server-reflexive (`srflx`) candidate matching this exact socket's NAT mapping.
async fn probe_srflx_on_socket(sock: &UdpSocket) -> Option<SocketAddr> {
    async fn resolve_v4(srv: &str) -> Option<SocketAddr> {
        tokio::time::timeout(Duration::from_millis(180), tokio::net::lookup_host(srv))
            .await
            .ok()?
            .ok()?
            .find(|a| a.is_ipv4())
    }
    let (r0, r1, r2) = tokio::join!(
        resolve_v4(WEBRTC_STUN_SERVERS[0]),
        resolve_v4(WEBRTC_STUN_SERVERS[1]),
        resolve_v4(WEBRTC_STUN_SERVERS[2]),
    );
    let targets: Vec<SocketAddr> = [r0, r1, r2].into_iter().flatten().collect();
    if targets.is_empty() {
        return None;
    }
    let mut tx_ids = Vec::with_capacity(targets.len());
    for target in targets {
        let mut tx_id = [0u8; 12];
        rand::thread_rng().fill_bytes(&mut tx_id);
        let req = build_stun_binding_request(&tx_id);
        if sock.send_to(&req, target).await.is_ok() {
            tx_ids.push(tx_id);
        }
    }
    let deadline = tokio::time::Instant::now() + Duration::from_millis(240);
    let mut buf = [0u8; 256];
    while tokio::time::Instant::now() < deadline {
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        match tokio::time::timeout(rem, sock.recv_from(&mut buf)).await {
            Ok(Ok((n, _from))) => {
                for tx_id in &tx_ids {
                    if let Some(mapped) = parse_stun_binding_response(&buf[..n], tx_id) {
                        if !is_lan_or_private_ip(mapped.ip()) && !is_unusable_direct_ip(mapped.ip())
                        {
                            return Some(mapped);
                        }
                    }
                }
            }
            _ => break,
        }
    }
    None
}

struct BoundCandidateSocket {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
}

async fn bind_host_ice_sockets(rtc: &mut Rtc, enable_stun: bool) -> Result<Vec<BoundCandidateSocket>> {
    let mut bound: Vec<BoundCandidateSocket> = Vec::new();
    let mut primary_v4_idx: Option<usize> = None;

    // 1. Concrete RFC1918 LAN IPv4 sockets (enables <2ms same-LAN browser P2P)
    for ip in local_private_ipv4s() {
        if let Ok(sock) = UdpSocket::bind(SocketAddr::new(IpAddr::V4(ip), 0)).await {
            if let Ok(local_addr) = sock.local_addr() {
                if let Ok(cand) = Candidate::host(local_addr, Protocol::Udp) {
                    rtc.add_local_candidate(cand);
                    if primary_v4_idx.is_none() {
                        primary_v4_idx = Some(bound.len());
                    }
                    bound.push(BoundCandidateSocket {
                        socket: Arc::new(sock),
                        local_addr,
                    });
                }
            }
        }
    }

    // 2. Concrete Global Unicast IPv6 sockets (enables direct cross-ISP China IPv6 P2P)
    for ip6 in local_global_ipv6s() {
        if let Ok(sock) = UdpSocket::bind(SocketAddr::new(IpAddr::V6(ip6), 0)).await {
            if let Ok(local_addr) = sock.local_addr() {
                if let Ok(cand) = Candidate::host(local_addr, Protocol::Udp) {
                    rtc.add_local_candidate(cand);
                    bound.push(BoundCandidateSocket {
                        socket: Arc::new(sock),
                        local_addr,
                    });
                }
            }
        }
    }

    // 3. Loopback IPv4 socket (enables instant same-machine browser <-> Host testing & local demos)
    if let Ok(sock) = UdpSocket::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0)).await {
        if let Ok(local_addr) = sock.local_addr() {
            if let Ok(cand) = Candidate::host(local_addr, Protocol::Udp) {
                rtc.add_local_candidate(cand);
                bound.push(BoundCandidateSocket {
                    socket: Arc::new(sock),
                    local_addr,
                });
            }
        }
    }

    if bound.is_empty() {
        return Err(OpenUUError::Wan(
            "failed to bind any UDP sockets for WebRTC ICE".into(),
        ));
    }

    // 4. Probe external STUN `srflx` on the primary IPv4 socket (fast 280ms cap)
    if enable_stun {
        if let Some(idx) = primary_v4_idx {
            let base_addr = bound[idx].local_addr;
            if let Some(ext_addr) = probe_srflx_on_socket(&bound[idx].socket).await {
                if let Ok(srflx) = Candidate::server_reflexive(ext_addr, base_addr, Protocol::Udp) {
                    debug!(%ext_addr, %base_addr, "WebRTC Host gathered STUN srflx candidate");
                    rtc.add_local_candidate(srflx);
                }
            }
        }
    }

    Ok(bound)
}

fn new_str0m_rtc() -> Rtc {
    let provider = Arc::new(str0m::crypto::from_feature_flags());
    RtcConfig::new()
        .set_crypto_provider(provider)
        .set_sctp_max_buffered_amount(SCTP_MAX_BUFFERED_BYTES)
        .build(Instant::now())
}

/// Accepts a Browser SDP Offer, gathers Host ICE candidates (LAN IPv4 + Global IPv6 + Loopback + STUN),
/// sends back `WebRtcSignal(ANSWER)` on `iroh_ctrl_in_tx`, and spawns the background `str0m` P2P loop.
///
/// Incoming `ControlEnvelope`s arriving over `"openuu-ctrl"` are forwarded directly into `host_ctrl_out_tx`
/// so Host applications (macOS / Windows / Android) receive them identically to QUIC control messages.
pub async fn accept_browser_webrtc_offer(
    offer_sdp: &str,
    iroh_ctrl_in_tx: mpsc::Sender<Bytes>,
    host_ctrl_out_tx: mpsc::Sender<pb::ControlEnvelope>,
    enable_stun: bool,
) -> Result<(WebRtcBridgeHandle, String)> {
    let offer = SdpOffer::from_sdp_string(offer_sdp)
        .map_err(|e| OpenUUError::Protocol(format!("invalid WebRTC SDP offer: {e}")))?;

    let mut rtc = new_str0m_rtc();
    let sockets = bind_host_ice_sockets(&mut rtc, enable_stun).await?;

    let answer = rtc
        .sdp_api()
        .accept_offer(offer)
        .map_err(|e| OpenUUError::Protocol(format!("str0m accept_offer failed: {e}")))?;
    let answer_sdp = answer.to_sdp_string();

    // Immediately send SDP Answer over the authenticated `iroh` control stream
    let answer_env = pb::ControlEnvelope {
        seq: 0,
        payload: Some(pb::control_envelope::Payload::WebrtcSignal(
            pb::WebRtcSignal {
                kind: pb::web_rtc_signal::Kind::Answer as i32,
                sdp_or_candidate: answer_sdp.clone(),
                mid: String::new(),
                mline_index: 0,
            },
        )),
    };
    let framed_answer = encode_control(&answer_env)?;
    let _ = iroh_ctrl_in_tx.send(framed_answer).await;

    let (cmd_tx, cmd_rx) = mpsc::channel::<BridgeCommand>(96);
    let media_ready = Arc::new(AtomicBool::new(false));
    let ctrl_ready = Arc::new(AtomicBool::new(false));
    let alive = Arc::new(AtomicBool::new(true));
    let rtt_ms = Arc::new(AtomicU32::new(0));
    let remote_peer_addr = Arc::new(Mutex::new(None));
    let dropped_pframe_windows = Arc::new(Mutex::new(HashMap::new()));
    let last_kf_request = Arc::new(Mutex::new(HashMap::new()));

    let handle = WebRtcBridgeHandle {
        cmd_tx,
        host_ctrl_out_tx: host_ctrl_out_tx.clone(),
        media_ready: Arc::clone(&media_ready),
        ctrl_ready: Arc::clone(&ctrl_ready),
        alive: Arc::clone(&alive),
        rtt_ms: Arc::clone(&rtt_ms),
        remote_peer_addr: Arc::clone(&remote_peer_addr),
        dropped_pframe_windows: Arc::clone(&dropped_pframe_windows),
        last_kf_request: Arc::clone(&last_kf_request),
    };

    tokio::spawn(run_host_webrtc_loop(
        rtc,
        sockets,
        cmd_rx,
        iroh_ctrl_in_tx,
        host_ctrl_out_tx,
        media_ready,
        ctrl_ready,
        alive,
        rtt_ms,
        remote_peer_addr,
        dropped_pframe_windows,
        last_kf_request,
    ));

    Ok((handle, answer_sdp))
}

struct IncomingUdpPacket {
    destination: SocketAddr,
    source: SocketAddr,
    data: Vec<u8>,
}

#[allow(clippy::too_many_arguments)]
async fn run_host_webrtc_loop(
    mut rtc: Rtc,
    sockets: Vec<BoundCandidateSocket>,
    mut cmd_rx: mpsc::Receiver<BridgeCommand>,
    iroh_ctrl_in_tx: mpsc::Sender<Bytes>,
    host_ctrl_out_tx: mpsc::Sender<pb::ControlEnvelope>,
    media_ready: Arc<AtomicBool>,
    ctrl_ready: Arc<AtomicBool>,
    alive: Arc<AtomicBool>,
    rtt_ms: Arc<AtomicU32>,
    remote_peer_addr: Arc<Mutex<Option<SocketAddr>>>,
    dropped_pframe_windows: Arc<Mutex<HashMap<u32, Instant>>>,
    last_kf_request: Arc<Mutex<HashMap<u32, Instant>>>,
) {
    let (udp_rx_tx, mut udp_rx) = mpsc::channel::<IncomingUdpPacket>(256);
    let mut reader_tasks = Vec::with_capacity(sockets.len());

    let mut sock_map: HashMap<SocketAddr, Arc<UdpSocket>> = HashMap::with_capacity(sockets.len());
    let mut fallback_v4: Option<Arc<UdpSocket>> = None;
    let mut fallback_v6: Option<Arc<UdpSocket>> = None;

    for b in &sockets {
        sock_map.insert(b.local_addr, Arc::clone(&b.socket));
        if b.local_addr.is_ipv4() && !b.local_addr.ip().is_loopback() && fallback_v4.is_none() {
            fallback_v4 = Some(Arc::clone(&b.socket));
        } else if b.local_addr.is_ipv6() && fallback_v6.is_none() {
            fallback_v6 = Some(Arc::clone(&b.socket));
        }
        let sock = Arc::clone(&b.socket);
        let dest = b.local_addr;
        let tx = udp_rx_tx.clone();
        reader_tasks.push(tokio::spawn(async move {
            let mut buf = vec![0u8; 2048];
            loop {
                match sock.recv_from(&mut buf).await {
                    Ok((n, source)) if n > 0 => {
                        if tx
                            .send(IncomingUdpPacket {
                                destination: dest,
                                source,
                                data: buf[..n].to_vec(),
                            })
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    Ok(_) => {}
                    Err(_) => break,
                }
            }
        }));
    }
    drop(udp_rx_tx);

    let mut ctrl_chan_id: Option<ChannelId> = None;
    let mut media_chan_id: Option<ChannelId> = None;
    let mut ctrl_reassembler = ChunkReassembler::default();
    let mut next_ctrl_msg_id: u32 = 1;
    let mut next_media_msg_id: u32 = 1;
    let mut announced_ready = false;
    let started_at = Instant::now();

    let send_udp = |source: SocketAddr, dest: SocketAddr, bytes: &[u8]| {
        let sock = sock_map.get(&source).or_else(|| {
            if dest.is_ipv4() {
                fallback_v4.as_ref().or_else(|| sockets.first().map(|s| &s.socket))
            } else {
                fallback_v6.as_ref().or_else(|| sockets.first().map(|s| &s.socket))
            }
        });
        if let Some(s) = sock {
            let _ = s.try_send_to(bytes, dest);
        }
    };

    'outer: loop {
        // Strictly obey str0m single-mutation invariant: drain `poll_output` until `Output::Timeout`.
        let next_timeout = loop {
            match rtc.poll_output() {
                Ok(Output::Timeout(t)) => break t,
                Ok(Output::Transmit(tx)) => {
                    send_udp(tx.source, tx.destination, &tx.contents);
                }
                Ok(Output::Event(evt)) => match evt {
                    Event::Connected => {
                        info!("WebRTC P2P DTLS connected");
                    }
                    Event::IceConnectionStateChange(state) => {
                        debug!(?state, "WebRTC Host ICE state changed");
                        if matches!(state, IceConnectionState::Disconnected) {
                            info!("WebRTC Host ICE disconnected; falling back to iroh");
                            break 'outer;
                        }
                    }
                    Event::ChannelOpen(cid, label) => {
                        info!(%label, ?cid, "WebRTC Host DataChannel opened");
                        if label == DC_LABEL_CONTROL {
                            ctrl_chan_id = Some(cid);
                            ctrl_ready.store(true, Ordering::Release);
                        } else if label == DC_LABEL_MEDIA {
                            media_chan_id = Some(cid);
                            media_ready.store(true, Ordering::Release);
                        }
                        if !announced_ready && ctrl_chan_id.is_some() && media_chan_id.is_some() {
                            announced_ready = true;
                            let ready_env = pb::ControlEnvelope {
                                seq: 0,
                                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                                    pb::WebRtcSignal {
                                        kind: pb::web_rtc_signal::Kind::UpgradeReady as i32,
                                        sdp_or_candidate: String::new(),
                                        mid: String::new(),
                                        mline_index: 0,
                                    },
                                )),
                            };
                            if let Ok(framed) = encode_control(&ready_env) {
                                let _ = iroh_ctrl_in_tx.try_send(framed);
                            }
                        }
                    }
                    Event::ChannelClose(cid) => {
                        if ctrl_chan_id == Some(cid) {
                            ctrl_chan_id = None;
                            ctrl_ready.store(false, Ordering::Release);
                        }
                        if media_chan_id == Some(cid) {
                            media_chan_id = None;
                            media_ready.store(false, Ordering::Release);
                        }
                        if ctrl_chan_id.is_none() && media_chan_id.is_none() {
                            break 'outer;
                        }
                    }
                    Event::ChannelData(cd) => {
                        if ctrl_chan_id == Some(cd.id) {
                            if let Some((DC_KIND_CONTROL, payload)) =
                                ctrl_reassembler.push(&cd.data)
                            {
                                match decode_control_payload(&payload) {
                                    Ok(env) => {
                                        if let Some(pb::control_envelope::Payload::Ping(p)) =
                                            &env.payload
                                        {
                                            // Fast-path Pong right back on WebRTC control channel for exact P2P RTT!
                                            let pong = pb::ControlEnvelope {
                                                seq: env.seq,
                                                payload: Some(
                                                    pb::control_envelope::Payload::Pong(pb::Pong {
                                                        timestamp_us: p.timestamp_us,
                                                    }),
                                                ),
                                            };
                                            if let Ok(framed) = encode_control(&pong) {
                                                if framed.len() > 4 {
                                                    let chunks = chunk_dc_message(
                                                        DC_KIND_CONTROL,
                                                        next_ctrl_msg_id,
                                                        &framed[4..],
                                                    );
                                                    next_ctrl_msg_id =
                                                        next_ctrl_msg_id.wrapping_add(1);
                                                    if let Some(mut ch) = rtc.channel(cd.id) {
                                                        for c in chunks {
                                                            let _ = ch.write(true, &c);
                                                        }
                                                    }
                                                }
                                            }
                                        } else {
                                            let _ = host_ctrl_out_tx.try_send(env);
                                        }
                                    }
                                    Err(e) => {
                                        warn!("failed to decode WebRTC control protobuf: {e}");
                                    }
                                }
                            }
                        }
                    }
                    Event::PeerStats(stats) => {
                        if let Some(rtt) = stats.egress_loss_fraction.map(|_| ()).and(None::<u32>) {
                            rtt_ms.store(rtt, Ordering::Relaxed);
                        }
                    }
                    _ => {}
                },
                Err(e) => {
                    debug!("str0m poll_output error: {e}");
                    break 'outer;
                }
            }
        };

        if !rtc.is_alive() {
            break 'outer;
        }

        // If ICE hasn't opened DataChannels within 15 seconds, clean up UDP sockets cleanly.
        if !announced_ready && started_at.elapsed() > Duration::from_secs(15) {
            debug!("WebRTC P2P negotiation timed out after 15s; releasing bridge");
            break 'outer;
        }

        let wait_dur = next_timeout
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(1))
            .min(Duration::from_millis(500));

        tokio::select! {
            biased;
            pkt = udp_rx.recv() => {
                let Some(pkt) = pkt else { break 'outer; };
                if let Ok(receive) = Receive::new(Protocol::Udp, pkt.source, pkt.destination, &pkt.data) {
                    let input = Input::Receive(Instant::now(), receive);
                    if rtc.accepts(&input) {
                        if let Ok(mut guard) = remote_peer_addr.lock() {
                            *guard = Some(pkt.source);
                        }
                        if let Err(e) = rtc.handle_input(input) {
                            debug!("str0m handle_input(receive) error: {e}");
                            break 'outer;
                        }
                    }
                }
            }
            cmd = cmd_rx.recv() => {
                let Some(cmd) = cmd else { break 'outer; };
                match cmd {
                    BridgeCommand::Shutdown => {
                        rtc.disconnect();
                        break 'outer;
                    }
                    BridgeCommand::RemoteIceCandidate(cand_str) => {
                        let cleaned = cand_str.trim().trim_start_matches("a=");
                        if !cleaned.is_empty() {
                            match Candidate::from_sdp_string(cleaned) {
                                Ok(c) => {
                                    debug!(%cleaned, "added remote trickle ICE candidate");
                                    rtc.add_remote_candidate(c);
                                }
                                Err(e) => {
                                    debug!(%cleaned, "ignoring unparseable trickle ICE candidate: {e}");
                                }
                            }
                        }
                    }
                    BridgeCommand::SendControl(pb_bytes) => {
                        if let Some(cid) = ctrl_chan_id {
                            let chunks = chunk_dc_message(DC_KIND_CONTROL, next_ctrl_msg_id, &pb_bytes);
                            next_ctrl_msg_id = next_ctrl_msg_id.wrapping_add(1);
                            if let Some(mut ch) = rtc.channel(cid) {
                                for c in chunks {
                                    let _ = ch.write(true, &c);
                                }
                            }
                        }
                    }
                    BridgeCommand::SendMedia { kind, payload } => {
                        if let Some(cid) = media_chan_id {
                            if let Some(mut ch) = rtc.channel(cid) {
                                let buffered = ch.buffered_amount();
                                if kind == DC_KIND_VIDEO && payload.len() >= 7 {
                                    let is_idr = (payload[1] & VIDEO_FLAG_KEYFRAME) != 0;
                                    let win_id = u32::from_be_bytes([
                                        payload[3], payload[4], payload[5], payload[6],
                                    ]);
                                    if !is_idr
                                        && (buffered > MEDIA_BACKPRESSURE_DROP_BYTES
                                            || buffered.saturating_add(payload.len()) > SCTP_MAX_BUFFERED_BYTES)
                                    {
                                        if let Ok(mut map) = dropped_pframe_windows.lock() {
                                            map.insert(win_id, Instant::now());
                                        }
                                        trigger_host_keyframe_recovery(
                                            &host_ctrl_out_tx,
                                            &last_kf_request,
                                            win_id,
                                        );
                                        continue;
                                    }
                                    if is_idr {
                                        if let Ok(mut map) = dropped_pframe_windows.lock() {
                                            map.remove(&win_id);
                                        }
                                    }
                                } else if kind == DC_KIND_AUDIO {
                                    let is_cfg = payload.len() >= 2 && (payload[1] & AUDIO_FLAG_CONFIG) != 0;
                                    if !is_cfg && buffered > MEDIA_BACKPRESSURE_DROP_BYTES {
                                        continue;
                                    }
                                }
                                let chunks = chunk_dc_message(kind, next_media_msg_id, &payload);
                                next_media_msg_id = next_media_msg_id.wrapping_add(1);
                                for c in chunks {
                                    match ch.write(true, &c) {
                                        Ok(true) => {}
                                        Ok(false) | Err(_) => {
                                            if kind == DC_KIND_VIDEO && payload.len() >= 7 {
                                                let win_id = u32::from_be_bytes([
                                                    payload[3], payload[4], payload[5], payload[6],
                                                ]);
                                                if let Ok(mut map) = dropped_pframe_windows.lock() {
                                                    map.insert(win_id, Instant::now());
                                                }
                                                trigger_host_keyframe_recovery(
                                                    &host_ctrl_out_tx,
                                                    &last_kf_request,
                                                    win_id,
                                                );
                                            }
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            _ = tokio::time::sleep(wait_dur) => {
                if let Err(e) = rtc.handle_input(Input::Timeout(Instant::now())) {
                    debug!("str0m handle_input(timeout) error: {e}");
                    break 'outer;
                }
            }
        }
    }

    alive.store(false, Ordering::Release);
    media_ready.store(false, Ordering::Release);
    ctrl_ready.store(false, Ordering::Release);
    for t in reader_tasks {
        t.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{AudioCodec, AudioFrame, VideoCodec, VideoFrame, VIDEO_HEADER_LEN};

    #[test]
    fn chunk_and_reassemble_small_and_large_frames() {
        let mut reassembler = ChunkReassembler::default();

        // Small single-chunk frame
        let small = b"hello-control-payload";
        let chunks = chunk_dc_message(DC_KIND_CONTROL, 1, small);
        assert_eq!(chunks.len(), 1);
        let (kind, out) = reassembler.push(&chunks[0]).unwrap();
        assert_eq!(kind, DC_KIND_CONTROL);
        assert_eq!(out, small);

        // Large 80 KiB IDR video frame (requires 6 chunks)
        let large: Vec<u8> = (0..(80 * 1024)).map(|i| (i % 251) as u8).collect();
        let chunks = chunk_dc_message(DC_KIND_VIDEO, 42, &large);
        assert_eq!(chunks.len(), 6);
        let mut final_msg = None;
        for (i, c) in chunks.iter().enumerate() {
            let res = reassembler.push(c);
            if i + 1 < chunks.len() {
                assert!(res.is_none());
            } else {
                final_msg = res;
            }
        }
        let (kind, out) = final_msg.unwrap();
        assert_eq!(kind, DC_KIND_VIDEO);
        assert_eq!(out, large);
    }

    #[tokio::test]
    async fn loopback_str0m_webrtc_datachannel_control_and_chunked_video() {
        // Spin up a mock browser-side str0m client creating `"openuu-ctrl"` and `"openuu-media"`
        let client_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let client_addr = client_sock.local_addr().unwrap();

        let mut client_rtc = new_str0m_rtc();
        client_rtc.add_local_candidate(Candidate::host(client_addr, Protocol::Udp).unwrap());
        let mut sdp_api = client_rtc.sdp_api();
        let client_ctrl_cid = sdp_api.add_channel(DC_LABEL_CONTROL.to_string());
        let client_media_cid = sdp_api.add_channel(DC_LABEL_MEDIA.to_string());
        let (offer, pending) = sdp_api.apply().unwrap();
        let offer_sdp = offer.to_sdp_string();

        // Host accepts the browser's SDP offer (disable external STUN in unit test for deterministic speed)
        let (iroh_ctrl_tx, mut iroh_ctrl_rx) = mpsc::channel::<Bytes>(16);
        let (host_ctrl_tx, mut host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(16);
        let (host_bridge, answer_sdp) =
            accept_browser_webrtc_offer(&offer_sdp, iroh_ctrl_tx, host_ctrl_tx, false)
                .await
                .unwrap();

        // Verify SDP Answer was emitted on the iroh control stream
        let framed_ans = iroh_ctrl_rx.recv().await.unwrap();
        let ans_env = decode_control_payload(&framed_ans[4..]).unwrap();
        match ans_env.payload {
            Some(pb::control_envelope::Payload::WebrtcSignal(sig)) => {
                assert_eq!(sig.kind, pb::web_rtc_signal::Kind::Answer as i32);
                assert_eq!(sig.sdp_or_candidate, answer_sdp);
            }
            other => panic!("expected WebRtcSignal::Answer, got {other:?}"),
        }

        let answer = str0m::change::SdpAnswer::from_sdp_string(&answer_sdp).unwrap();
        client_rtc.sdp_api().accept_answer(pending, answer).unwrap();

        // Drive client str0m event loop until both channels open, send control -> Host, receive 64 KiB video -> Client
        let mut client_ctrl_open = false;
        let mut client_media_open = false;
        let mut sent_text_to_host = false;
        let mut sent_video_to_client = false;
        let mut received_video: Option<Vec<u8>> = None;
        let mut received_audio: Option<Vec<u8>> = None;
        let mut media_reassembler = ChunkReassembler::default();
        let mut buf = vec![0u8; 2048];

        let big_video = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 77,
            timestamp_us: 999_000,
            width: 1920,
            height: 1080,
            payload: Bytes::from(vec![0xAAu8; 64 * 1024]),
        };
        let big_video_wire = big_video.encode_frame();

        let sample_audio = AudioFrame {
            codec: AudioCodec::AacLc,
            flags: 0,
            channels: 2,
            sample_rate: 48_000,
            timestamp_us: 1_021_333,
            payload: Bytes::from_static(&[0x21, 0x10, 0x04, 0x60]),
        };
        let sample_audio_wire = sample_audio.encode_frame().unwrap();

        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline && (received_video.is_none() || received_audio.is_none()) {
            let timeout = loop {
                match client_rtc.poll_output().unwrap() {
                    Output::Timeout(t) => break t,
                    Output::Transmit(t) => {
                        let _ = client_sock.send_to(&t.contents, t.destination).await;
                    }
                    Output::Event(Event::ChannelOpen(cid, _label)) => {
                        if cid == client_ctrl_cid {
                            client_ctrl_open = true;
                        }
                        if cid == client_media_cid {
                            client_media_open = true;
                        }
                    }
                    Output::Event(Event::ChannelData(cd)) => {
                        if cd.id == client_media_cid {
                            if let Some((kind, full)) = media_reassembler.push(&cd.data) {
                                if kind == DC_KIND_VIDEO {
                                    received_video = Some(full);
                                } else if kind == DC_KIND_AUDIO {
                                    received_audio = Some(full);
                                }
                            }
                        }
                    }
                    _ => {}
                }
            };

            if client_ctrl_open && !sent_text_to_host {
                sent_text_to_host = true;
                let env = pb::ControlEnvelope {
                    seq: 11,
                    payload: Some(pb::control_envelope::Payload::TextCommit(
                        pb::TextCommitEvent {
                            window_id: 77,
                            text: "WebRTC直连打字测试".to_string(),
                        },
                    )),
                };
                let framed = encode_control(&env).unwrap();
                let chunks = chunk_dc_message(DC_KIND_CONTROL, 1, &framed[4..]);
                let mut ch = client_rtc.channel(client_ctrl_cid).unwrap();
                for c in chunks {
                    assert!(ch.write(true, &c).unwrap());
                }
                continue;
            }

            if client_media_open && host_bridge.is_media_ready() && !sent_video_to_client {
                sent_video_to_client = true;
                assert!(host_bridge.try_send_media(DC_KIND_VIDEO, big_video_wire.clone()));
                assert!(host_bridge.try_send_media(DC_KIND_AUDIO, sample_audio_wire.clone()));
            }

            let wait = timeout
                .saturating_duration_since(Instant::now())
                .max(Duration::from_millis(1))
                .min(Duration::from_millis(20));
            match tokio::time::timeout(wait, client_sock.recv_from(&mut buf)).await {
                Ok(Ok((n, source))) => {
                    if let Ok(r) = Receive::new(Protocol::Udp, source, client_addr, &buf[..n]) {
                        let inp = Input::Receive(Instant::now(), r);
                        if client_rtc.accepts(&inp) {
                            client_rtc.handle_input(inp).unwrap();
                        }
                    }
                }
                _ => {
                    client_rtc.handle_input(Input::Timeout(Instant::now())).unwrap();
                }
            }
        }

        // Verify Host received TextCommit over WebRTC `"openuu-ctrl"`
        let got_env = tokio::time::timeout(Duration::from_secs(2), host_ctrl_rx.recv())
            .await
            .unwrap()
            .unwrap();
        match got_env.payload {
            Some(pb::control_envelope::Payload::TextCommit(tc)) => {
                assert_eq!(tc.window_id, 77);
                assert_eq!(tc.text, "WebRTC直连打字测试");
            }
            other => panic!("expected TextCommit, got {other:?}"),
        }

        // Verify Client received full 64 KiB IDR video frame & audio frame over WebRTC `"openuu-media"`
        let vid_bytes = received_video.expect("client must receive chunked 64 KiB video frame");
        assert_eq!(vid_bytes.len(), VIDEO_HEADER_LEN + 64 * 1024);
        assert_eq!(vid_bytes, big_video_wire.as_ref());

        let aud_bytes = received_audio.expect("client must receive audio frame");
        assert_eq!(aud_bytes, sample_audio_wire.as_ref());

        // Verify telemetry reports LAN direct mode
        let tel = host_bridge.link_telemetry().expect("telemetry must be present");
        assert_eq!(tel.mode, LinkMode::Lan);

        host_bridge.shutdown();
    }

    #[tokio::test]
    async fn pframe_shed_triggers_host_keyframe_recovery_and_clears_on_idr() {
        let (cmd_tx, mut cmd_rx) = mpsc::channel::<BridgeCommand>(1);
        let (host_ctrl_tx, mut host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(8);
        let dropped = Arc::new(Mutex::new(HashMap::new()));
        let last_kf = Arc::new(Mutex::new(HashMap::new()));

        let handle = WebRtcBridgeHandle {
            cmd_tx,
            host_ctrl_out_tx: host_ctrl_tx,
            media_ready: Arc::new(AtomicBool::new(true)),
            ctrl_ready: Arc::new(AtomicBool::new(true)),
            alive: Arc::new(AtomicBool::new(true)),
            rtt_ms: Arc::new(AtomicU32::new(1)),
            remote_peer_addr: Arc::new(Mutex::new(None)),
            dropped_pframe_windows: Arc::clone(&dropped),
            last_kf_request: Arc::clone(&last_kf),
        };

        let make_frame = |is_idr: bool, win_id: u32| -> Bytes {
            VideoFrame {
                codec: VideoCodec::H264,
                flags: if is_idr { VIDEO_FLAG_KEYFRAME } else { 0 },
                window_id: win_id,
                timestamp_us: 1000,
                width: 1920,
                height: 1080,
                payload: Bytes::from_static(&[0, 0, 0, 1, 0x65, 0x88]),
            }
            .encode_frame()
        };

        const FULL_DESKTOP_ID: u32 = 0x7FFF_FF00;
        // Fill cmd_tx (capacity 1) with an initial P-frame
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, FULL_DESKTOP_ID)));
        // Second P-frame hits queue full -> sheds and MUST emit RequestKeyframe(FULL_DESKTOP_ID) to Host
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, FULL_DESKTOP_ID)));
        assert!(dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));

        let env = host_ctrl_rx
            .try_recv()
            .expect("P-frame shedding must immediately notify Host with RequestKeyframe");
        match env.payload {
            Some(pb::control_envelope::Payload::RequestKeyframe(rk)) => {
                assert_eq!(rk.window_id, FULL_DESKTOP_ID);
            }
            other => panic!("expected RequestKeyframe, got {other:?}"),
        }

        // Subsequent IDR clears the shed state for that window
        let _ = cmd_rx.try_recv();
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(true, FULL_DESKTOP_ID)));
        assert!(!dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));
    }

    #[test]
    fn idr_command_queue_full_is_not_reported_as_sent() {
        let (cmd_tx, mut cmd_rx) = mpsc::channel::<BridgeCommand>(1);
        let (host_ctrl_tx, _host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(8);
        let dropped = Arc::new(Mutex::new(HashMap::new()));
        let last_kf = Arc::new(Mutex::new(HashMap::new()));
        let handle = WebRtcBridgeHandle {
            cmd_tx,
            host_ctrl_out_tx: host_ctrl_tx,
            media_ready: Arc::new(AtomicBool::new(true)),
            ctrl_ready: Arc::new(AtomicBool::new(true)),
            alive: Arc::new(AtomicBool::new(true)),
            rtt_ms: Arc::new(AtomicU32::new(1)),
            remote_peer_addr: Arc::new(Mutex::new(None)),
            dropped_pframe_windows: Arc::clone(&dropped),
            last_kf_request: Arc::clone(&last_kf),
        };
        let make_frame = |is_idr: bool| -> Bytes {
            VideoFrame {
                codec: VideoCodec::H264,
                flags: if is_idr { VIDEO_FLAG_KEYFRAME } else { 0 },
                window_id: 81,
                timestamp_us: 1,
                width: 1280,
                height: 720,
                payload: Bytes::from_static(&[0, 0, 0, 1, 0x65]),
            }
            .encode_frame()
        };

        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false)));
        assert!(
            !handle.try_send_media(DC_KIND_VIDEO, make_frame(true)),
            "IDR 未进入 WebRTC 命令队列时不能报告为已发送"
        );
        assert!(
            dropped.lock().unwrap().contains_key(&81),
            "失败的 IDR 必须重新建立 P 帧门禁"
        );

        let _ = cmd_rx.try_recv();
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(true)));
        assert!(!dropped.lock().unwrap().contains_key(&81));
    }
}
