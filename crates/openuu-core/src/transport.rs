use std::io::{Read, Write};
use std::net::{IpAddr, Ipv6Addr, SocketAddr, UdpSocket};
use std::path::PathBuf;
use std::str::FromStr;
use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex, Once};
use std::time::{Duration, Instant};

use bytes::Bytes;
use iroh::{EndpointAddr, PublicKey, Signature};
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{Connection, Endpoint, EndpointConfig, RecvStream, SendStream, TransportConfig, VarInt};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use tokio::sync::mpsc;
use tracing::{debug, warn};

use crate::error::{OpenUUError, Result};
use crate::identity::{sha256_hex, DeviceIdentity};
use crate::protocol::{
    decode_control_payload, encode_control, pb, AudioFrame, StreamType, VideoFrame,
    AUDIO_FLAG_CONFIG, AUDIO_HEADER_LEN, MAX_CONTROL_FRAME_LEN, PROTOCOL_VERSION, VIDEO_HEADER_LEN,
};
use crate::wan::{
    inspect_iroh_connection, is_lan_or_private_ip, LinkMode, LinkTelemetry, PinRateLimiter,
    ALPN_OPENUU,
};
use crate::webrtc_p2p::{
    accept_browser_webrtc_offer, WebRtcBridgeHandle, DC_KIND_AUDIO, DC_KIND_VIDEO,
};

static CRYPTO_INIT: Once = Once::new();

pub fn init_crypto() {
    CRYPTO_INIT.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

/// Verifies peer TLS 1.3 signature; if `expected_fingerprint` is provided (returning TrustedPeer),
/// enforces exact SHA-256 certificate fingerprint pinning to defeat MITM on public networks.
#[derive(Debug)]
struct PinnedOrTofuVerifier {
    expected_fingerprint: Option<String>,
}

impl ServerCertVerifier for PinnedOrTofuVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        if let Some(expected) = &self.expected_fingerprint {
            if !expected.is_empty() {
                let actual = sha256_hex(end_entity.as_ref());
                if !actual.eq_ignore_ascii_case(expected) {
                    return Err(rustls::Error::General(format!(
                        "TLS certificate fingerprint mismatch: expected {expected}, got {actual}"
                    )));
                }
            }
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// Low-latency LAN QUIC profile (safe 1200-byte initial MTU for WireGuard/Tailscale/IPv6 compatibility).
fn lan_transport_config() -> Arc<TransportConfig> {
    let mut cfg = TransportConfig::default();
    cfg.keep_alive_interval(Some(Duration::from_secs(2)));
    cfg.max_idle_timeout(Some(Duration::from_secs(8).try_into().unwrap()));
    cfg.stream_receive_window(VarInt::from_u32(16 * 1024 * 1024));
    cfg.receive_window(VarInt::from_u32(32 * 1024 * 1024));
    cfg.send_window(32 * 1024 * 1024);
    cfg.initial_rtt(Duration::from_millis(4));
    cfg.initial_mtu(1200);
    cfg.min_mtu(1200);
    cfg.mtu_discovery_config(None);
    let mut cubic = quinn::congestion::CubicConfig::default();
    cubic.initial_window(2 * 1024 * 1024);
    cfg.congestion_controller_factory(Arc::new(cubic));
    Arc::new(cfg)
}

/// WAN / Public IPv6 / DDNS QUIC profile: avoids 2 MiB initial burst that causes ISP router Bufferbloat.
fn wan_transport_config() -> Arc<TransportConfig> {
    let mut cfg = TransportConfig::default();
    cfg.keep_alive_interval(Some(Duration::from_secs(4)));
    cfg.max_idle_timeout(Some(Duration::from_secs(20).try_into().unwrap()));
    cfg.stream_receive_window(VarInt::from_u32(8 * 1024 * 1024));
    cfg.receive_window(VarInt::from_u32(16 * 1024 * 1024));
    cfg.send_window(16 * 1024 * 1024);
    cfg.initial_rtt(Duration::from_millis(40));
    cfg.initial_mtu(1200);
    cfg.min_mtu(1200);
    cfg.mtu_discovery_config(None);
    Arc::new(cfg)
}

// ============================================================================
// Unified QUIC Stream & Connection Abstraction (LAN Quinn + WAN Iroh)
// ============================================================================

#[derive(Clone)]
pub enum SessionBackend {
    Quinn(Connection),
    Iroh(iroh::endpoint::Connection),
}

enum BackendSendStream {
    Quinn(SendStream),
    Iroh(iroh::endpoint::SendStream),
}

enum BackendRecvStream {
    Quinn(RecvStream),
    Iroh(iroh::endpoint::RecvStream),
}

impl SessionBackend {
    async fn open_uni(&self) -> Result<BackendSendStream> {
        match self {
            Self::Quinn(c) => Ok(BackendSendStream::Quinn(c.open_uni().await?)),
            Self::Iroh(c) => c
                .open_uni()
                .await
                .map(BackendSendStream::Iroh)
                .map_err(|e| OpenUUError::Wan(format!("iroh open_uni failed: {e}"))),
        }
    }

    async fn accept_uni(&self) -> Result<BackendRecvStream> {
        match self {
            Self::Quinn(c) => Ok(BackendRecvStream::Quinn(c.accept_uni().await?)),
            Self::Iroh(c) => c
                .accept_uni()
                .await
                .map(BackendRecvStream::Iroh)
                .map_err(|e| OpenUUError::Wan(format!("iroh accept_uni failed: {e}"))),
        }
    }

    fn export_channel_binding(&self) -> Option<[u8; 32]> {
        let mut out = [0u8; 32];
        let ok = match self {
            Self::Quinn(c) => c
                .export_keying_material(&mut out, b"openuu-auth-v1", b"")
                .is_ok(),
            Self::Iroh(c) => c
                .export_keying_material(&mut out, b"openuu-auth-v1", b"")
                .is_ok(),
        };
        if ok {
            Some(out)
        } else {
            None
        }
    }

    fn close(&self, code: u32, reason: &[u8]) {
        match self {
            Self::Quinn(c) => c.close(code.into(), reason),
            Self::Iroh(c) => c.close(code.into(), reason),
        }
    }

    pub fn link_telemetry(&self) -> LinkTelemetry {
        match self {
            Self::Quinn(c) => {
                let addr = c.remote_address();
                let mode = if is_lan_or_private_ip(addr.ip()) {
                    LinkMode::Lan
                } else {
                    LinkMode::WanDirect
                };
                let rtt_ms = c.rtt().as_millis().min(9999) as u32;
                LinkTelemetry {
                    mode,
                    rtt_ms,
                    remote_addr: addr.to_string(),
                }
            }
            Self::Iroh(c) => inspect_iroh_connection(c),
        }
    }
}

impl BackendSendStream {
    async fn write_all(&mut self, bytes: &[u8]) -> Result<()> {
        match self {
            Self::Quinn(s) => Ok(s.write_all(bytes).await?),
            Self::Iroh(s) => s
                .write_all(bytes)
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh write failed: {e}"))),
        }
    }

    fn finish(&mut self) {
        match self {
            Self::Quinn(s) => {
                let _ = s.finish();
            }
            Self::Iroh(s) => {
                let _ = s.finish();
            }
        }
    }

    fn reset_zero(&mut self) {
        match self {
            Self::Quinn(s) => {
                let _ = s.reset(0u32.into());
            }
            Self::Iroh(s) => {
                let _ = s.reset(0u32.into());
            }
        }
    }
}

impl BackendRecvStream {
    async fn read_exact(&mut self, buf: &mut [u8]) -> Result<()> {
        match self {
            Self::Quinn(s) => Ok(s.read_exact(buf).await?),
            Self::Iroh(s) => s
                .read_exact(buf)
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh read_exact failed: {e}"))),
        }
    }

    async fn read_chunk(&mut self, buf: &mut [u8]) -> Result<Option<usize>> {
        match self {
            Self::Quinn(s) => s
                .read(buf)
                .await
                .map_err(|e| OpenUUError::Protocol(format!("quinn read failed: {e}"))),
            Self::Iroh(s) => s
                .read(buf)
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh read failed: {e}"))),
        }
    }

    fn stop_zero(&mut self) {
        match self {
            Self::Quinn(s) => {
                let _ = s.stop(0u32.into());
            }
            Self::Iroh(s) => {
                let _ = s.stop(0u32.into());
            }
        }
    }
}

static CANCELLED_BLOBS: std::sync::LazyLock<std::sync::Mutex<std::collections::VecDeque<String>>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::VecDeque::new()));

pub fn cancel_incoming_blob(blob_id: &str) {
    if blob_id.is_empty() {
        return;
    }
    if let Ok(mut guard) = CANCELLED_BLOBS.lock() {
        if !guard.iter().any(|x| x == blob_id) {
            if guard.len() >= 256 {
                guard.pop_front();
            }
            guard.push_back(blob_id.to_string());
        }
    }
}

fn is_blob_cancelled(blob_id: &str) -> bool {
    CANCELLED_BLOBS
        .lock()
        .map(|g| g.iter().any(|x| x == blob_id))
        .unwrap_or(false)
}

/// Sign TLS 1.3 channel-bound authentication token `"<endpoint_id>:<sig_hex>"` so peer identity cannot be
/// spoofed or replayed over either LAN Quinn or WAN Iroh.
fn create_channel_auth_proof(identity: &DeviceIdentity, backend: &SessionBackend) -> String {
    let ep_id = identity.endpoint_id_str();
    let Some(ekm) = backend.export_channel_binding() else {
        return ep_id;
    };
    let mut msg = Vec::with_capacity(32 + identity.device_id.len() + 16);
    msg.extend_from_slice(b"openuu-bind:");
    msg.extend_from_slice(&ekm);
    msg.extend_from_slice(identity.device_id.as_bytes());
    let sig_hex = identity.sign_hex(&msg);
    format!("{ep_id}:{sig_hex}")
}

/// Verify channel-bound proof and return the cryptographically authenticated `EndpointId` (if valid).
fn verify_channel_auth_proof(
    proof: &str,
    claimed_device_id: &str,
    backend: &SessionBackend,
) -> Option<String> {
    // On Iroh connections, TLS 1.3 already mutually authenticated `conn.remote_id()`!
    if let SessionBackend::Iroh(conn) = backend {
        return Some(conn.remote_id().to_string());
    }
    let (ep_id_str, sig_hex) = proof.split_once(':')?;
    let pk = PublicKey::from_str(ep_id_str).ok()?;
    let sig_bytes: [u8; 64] = hex::decode(sig_hex).ok()?.try_into().ok()?;
    let sig = Signature::from_bytes(&sig_bytes);
    let ekm = backend.export_channel_binding()?;
    let mut msg = Vec::with_capacity(32 + claimed_device_id.len() + 16);
    msg.extend_from_slice(b"openuu-bind:");
    msg.extend_from_slice(&ekm);
    msg.extend_from_slice(claimed_device_id.as_bytes());
    pk.verify(&msg, &sig).ok()?;
    Some(pk.to_string())
}

fn extract_quinn_peer_cert_fingerprint(conn: &Connection) -> Option<String> {
    let any = conn.peer_identity()?;
    let certs = any.downcast_ref::<Vec<CertificateDer<'static>>>()?;
    let first = certs.first()?;
    Some(sha256_hex(first.as_ref()))
}

const VIDEO_QUEUE_MAX_WINDOWS: usize = 64;
const VIDEO_QUEUE_MAX_FRAMES_PER_WINDOW: usize = 24;
const VIDEO_QUEUE_RECOVERY_GRACE: Duration = Duration::from_secs(8);

#[derive(Default)]
struct VideoQueueWindow {
    enqueued: VecDeque<(u64, Instant)>,
    empty_since: Option<Instant>,
}

#[derive(Default)]
struct VideoQueueState {
    windows: HashMap<u32, VideoQueueWindow>,
    next_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoQueueWindowSnapshot {
    pub window_id: u32,
    pub oldest_frame_age_ms: u32,
    pub queued_frames: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VideoQueueSnapshot {
    pub oldest_frame_age_ms: u32,
    pub queued_frames: u32,
    pub windows: Vec<VideoQueueWindowSnapshot>,
}

#[derive(Default)]
pub struct VideoQueueTracker {
    state: Mutex<VideoQueueState>,
}

impl VideoQueueTracker {
    fn note_skipped(&self) -> u64 {
        let Ok(mut state) = self.state.lock() else {
            return 0;
        };
        state.next_id += 1;
        state.next_id
    }

    fn note_enqueued(&self, window_id: u32, now: Instant) -> u64 {
        let Ok(mut state) = self.state.lock() else {
            return 0;
        };
        if !state.windows.contains_key(&window_id)
            && state.windows.len() >= VIDEO_QUEUE_MAX_WINDOWS
        {
            let victim = state
                .windows
                .iter()
                .min_by_key(|(_, w)| w.enqueued.front().map(|(_, at)| *at))
                .map(|(id, _)| *id);
            if let Some(victim) = victim {
                state.windows.remove(&victim);
            }
        }
        state.next_id += 1;
        let id = state.next_id;
        let entry = state.windows.entry(window_id).or_default();
        entry.empty_since = None;
        if entry.enqueued.len() >= VIDEO_QUEUE_MAX_FRAMES_PER_WINDOW {
            return id;
        }
        entry.enqueued.push_back((id, now));
        id
    }

    fn note_completed(&self, window_id: u32, id: u64) {
        let Ok(mut state) = self.state.lock() else {
            return;
        };
        let Some(entry) = state.windows.get_mut(&window_id) else {
            return;
        };
        entry.enqueued.retain(|(queued_id, _)| *queued_id != id);
        if entry.enqueued.is_empty() {
            entry.empty_since = Some(Instant::now());
        }
    }

    fn clear(&self) {
        if let Ok(mut state) = self.state.lock() {
            state.windows.clear();
        }
    }

    pub fn snapshot(&self, now: Instant) -> VideoQueueSnapshot {
        let Ok(state) = self.state.lock() else {
            return VideoQueueSnapshot {
                oldest_frame_age_ms: 0,
                queued_frames: 0,
                windows: Vec::new(),
            };
        };
        let mut windows: Vec<VideoQueueWindowSnapshot> = state
            .windows
            .iter()
            .filter_map(|(id, entry)| {
                let oldest = entry.enqueued.front();
                if oldest.is_none()
                    && entry
                        .empty_since
                        .is_none_or(|empty| now.saturating_duration_since(empty) > VIDEO_QUEUE_RECOVERY_GRACE)
                {
                    return None;
                }
                Some(VideoQueueWindowSnapshot {
                    window_id: *id,
                    oldest_frame_age_ms: oldest
                        .map(|(_, at)| now.saturating_duration_since(*at).as_millis().min(u32::MAX as u128) as u32)
                        .unwrap_or(0),
                    queued_frames: entry.enqueued.len().min(u32::MAX as usize) as u32,
                })
            })
            .collect();
        windows.sort_by_key(|w| std::cmp::Reverse(w.oldest_frame_age_ms));
        VideoQueueSnapshot {
            oldest_frame_age_ms: windows.first().map(|w| w.oldest_frame_age_ms).unwrap_or(0),
            queued_frames: windows.iter().map(|w| w.queued_frames).sum(),
            windows,
        }
    }
}

#[derive(Clone)]
struct QueuedVideoFrame {
    bytes: Bytes,
    window_id: u32,
    queue_id: u64,
}

#[derive(Default)]
struct KeyframeRecovery {
    latest_requested: std::collections::HashMap<u32, u64>,
    pending: std::collections::HashMap<u32, QueuedVideoFrame>,
    pumping: std::collections::HashSet<u32>,
    dropped_pframes_after: std::collections::HashMap<u32, u64>,
    route_retry_active: std::collections::HashSet<u32>,
}

#[derive(Default)]
struct VideoGopGate {
    waiting_for_idr_at_least: std::collections::HashMap<u32, u64>,
    sent_idr: std::collections::HashMap<u32, u64>,
}

impl VideoGopGate {
    fn should_send(
        &mut self,
        window_id: u32,
        queue_id: u64,
        is_idr: bool,
        latest_requested: Option<u64>,
    ) -> bool {
        if let Some(boundary) = self.waiting_for_idr_at_least.get(&window_id).copied() {
            if queue_id < boundary {
                return false;
            }
            if !is_idr && self.sent_idr.get(&window_id).copied().unwrap_or(0) < boundary {
                return false;
            }
            self.waiting_for_idr_at_least.remove(&window_id);
        }
        if is_idr {
            if let Some(latest) = latest_requested {
                if queue_id < latest {
                    if self.sent_idr.get(&window_id).copied().unwrap_or(0) < latest {
                        self.waiting_for_idr_at_least.insert(window_id, latest);
                    }
                    return false;
                }
            }
        }
        true
    }

    fn wait_for_next_idr(&mut self, window_id: u32, failed_queue_id: u64) {
        self.waiting_for_idr_at_least
            .insert(window_id, failed_queue_id.saturating_add(1));
    }

    fn note_idr_sent(&mut self, window_id: u32, queue_id: u64) {
        let entry = self.sent_idr.entry(window_id).or_insert(queue_id);
        *entry = (*entry).max(queue_id);
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum VideoSendRoute {
    Quic,
    WebRtc,
}

#[derive(Default)]
struct VideoRouteState {
    active: std::collections::HashMap<u32, VideoSendRoute>,
}

impl VideoRouteState {
    fn active(&self, window_id: u32) -> Option<VideoSendRoute> {
        self.active.get(&window_id).copied()
    }

    fn can_send_pframe(&self, window_id: u32, webrtc_available: bool) -> bool {
        match self.active(window_id) {
            Some(VideoSendRoute::Quic) => true,
            Some(VideoSendRoute::WebRtc) => webrtc_available,
            None => false,
        }
    }

    fn should_try_webrtc(&self, window_id: u32, is_idr: bool, webrtc_available: bool) -> bool {
        webrtc_available
            && (is_idr || self.active(window_id) == Some(VideoSendRoute::WebRtc))
    }

    fn note_sent(&mut self, window_id: u32, route: VideoSendRoute) {
        self.active.insert(window_id, route);
    }

    fn needs_quic_stream_reset(&self, window_id: u32) -> bool {
        self.active(window_id) != Some(VideoSendRoute::Quic)
    }
}

const VIDEO_ROUTE_KEYFRAME_INTERVAL: Duration = Duration::from_millis(350);

fn start_route_keyframe_retry(
    ctrl_tx: mpsc::WeakSender<pb::ControlEnvelope>,
    recovery: Arc<std::sync::Mutex<KeyframeRecovery>>,
    window_id: u32,
) {
    let should_start = recovery
        .lock()
        .map(|mut state| state.route_retry_active.insert(window_id))
        .unwrap_or(false);
    if !should_start {
        return;
    }

    tokio::spawn(async move {
        for _ in 0..30 {
            if !pframes_dropped(&recovery, window_id) {
                break;
            }
            let Some(sender) = ctrl_tx.upgrade() else { break };
            let _ = sender.try_send(pb::ControlEnvelope {
                seq: 0,
                payload: Some(pb::control_envelope::Payload::RequestKeyframe(
                    pb::RequestKeyframe { window_id },
                )),
            });
            drop(sender);
            tokio::time::sleep(VIDEO_ROUTE_KEYFRAME_INTERVAL).await;
        }
        if let Ok(mut state) = recovery.lock() {
            state.route_retry_active.remove(&window_id);
        }
    });
}

fn mark_route_recovery_needed(
    gop_gate: &mut VideoGopGate,
    recovery: &Arc<std::sync::Mutex<KeyframeRecovery>>,
    reset_windows: &Arc<std::sync::Mutex<std::collections::HashSet<u32>>>,
    window_id: u32,
    queue_id: u64,
) {
    gop_gate.wait_for_next_idr(window_id, queue_id);
    mark_pframes_dropped(recovery, window_id, queue_id);
    if let Ok(mut reset) = reset_windows.lock() {
        reset.insert(window_id);
    }
}

fn note_keyframe_requested(
    recovery: &Arc<std::sync::Mutex<KeyframeRecovery>>,
    window_id: u32,
    queue_id: u64,
) -> Option<u64> {
    if let Ok(mut state) = recovery.lock() {
        state.latest_requested.insert(window_id, queue_id);
        state.pending.remove(&window_id).map(|old| old.queue_id)
    } else {
        None
    }
}

fn acknowledge_keyframe_sent(
    recovery: &Arc<std::sync::Mutex<KeyframeRecovery>>,
    window_id: u32,
    queue_id: u64,
) {
    if let Ok(mut state) = recovery.lock() {
        let is_latest = state
            .latest_requested
            .get(&window_id)
            .is_some_and(|latest| *latest == queue_id);
        let has_later_drop = state
            .dropped_pframes_after
            .get(&window_id)
            .is_some_and(|drop_id| *drop_id > queue_id);
        if is_latest && !has_later_drop {
            state.dropped_pframes_after.remove(&window_id);
        }
    }
}

fn mark_pframes_dropped(
    recovery: &Arc<std::sync::Mutex<KeyframeRecovery>>,
    window_id: u32,
    queue_id: u64,
) {
    if let Ok(mut state) = recovery.lock() {
        let entry = state.dropped_pframes_after.entry(window_id).or_insert(queue_id);
        *entry = (*entry).max(queue_id);
    }
}

fn pframes_dropped(recovery: &Arc<std::sync::Mutex<KeyframeRecovery>>, window_id: u32) -> bool {
    recovery
        .lock()
        .map(|state| state.dropped_pframes_after.contains_key(&window_id))
        .unwrap_or(false)
}

fn latest_requested_keyframe(
    recovery: &Arc<std::sync::Mutex<KeyframeRecovery>>,
    window_id: u32,
) -> Option<u64> {
    recovery
        .lock()
        .ok()
        .and_then(|state| state.latest_requested.get(&window_id).copied())
}

/// A live multiplexed QUIC session (used symmetrically by both Host and Client over LAN Quinn or WAN Iroh),
/// with optional transparent WebRTC P2P data-plane upgrade (`str0m`) for browser clients.
pub struct PeerSession {
    backend: SessionBackend,
    is_host: bool,
    authenticated_peer_key: Option<String>,
    webrtc_bridge: Arc<std::sync::RwLock<Option<WebRtcBridgeHandle>>>,
    control_in_tx: mpsc::Sender<(Bytes, bool)>,
    video_in_tx: mpsc::Sender<QueuedVideoFrame>,
    audio_in_tx: mpsc::Sender<Bytes>,
    video_queue: Arc<VideoQueueTracker>,
    reset_on_next_idr_windows: Arc<std::sync::Mutex<std::collections::HashSet<u32>>>,
    keyframe_recovery: Arc<std::sync::Mutex<KeyframeRecovery>>,
}

impl PeerSession {
    pub fn authenticated_peer_key(&self) -> Option<&str> {
        self.authenticated_peer_key.as_deref()
    }

    pub fn is_host(&self) -> bool {
        self.is_host
    }

    pub fn video_queue_snapshot(&self) -> VideoQueueSnapshot {
        self.video_queue.snapshot(Instant::now())
    }

    pub fn link_telemetry(&self) -> LinkTelemetry {
        if let Ok(guard) = self.webrtc_bridge.read() {
            if let Some(handle) = guard.as_ref() {
                if let Some(tel) = handle.link_telemetry() {
                    return tel;
                }
            }
        }
        self.backend.link_telemetry()
    }

    pub fn is_webrtc_p2p_active(&self) -> bool {
        self.webrtc_bridge
            .read()
            .ok()
            .and_then(|g| g.as_ref().map(|h| h.is_media_ready()))
            .unwrap_or(false)
    }

    pub fn iroh_connection(&self) -> Option<&iroh::endpoint::Connection> {
        match &self.backend {
            SessionBackend::Iroh(c) => Some(c),
            SessionBackend::Quinn(_) => None,
        }
    }

    /// Enqueue a reliable Protobuf control message in strict FIFO order without spawning a new task.
    pub fn try_send_control(&self, env: &pb::ControlEnvelope) -> Result<()> {
        let force_quic = matches!(
            env.payload,
            Some(pb::control_envelope::Payload::WebrtcSignal(_))
        );
        let framed = Bytes::from(encode_control(env)?);
        self.control_in_tx
            .try_send((framed, force_quic))
            .map_err(|_| OpenUUError::Protocol("control send queue full or closed".into()))
    }

    /// Send a reliable Protobuf control message on Stream 0 (or active WebRTC P2P control channel).
    pub async fn send_control(&self, env: &pb::ControlEnvelope) -> Result<()> {
        let force_quic = matches!(
            env.payload,
            Some(pb::control_envelope::Payload::WebrtcSignal(_))
        );
        let framed = Bytes::from(encode_control(env)?);
        self.control_in_tx
            .send((framed, force_quic))
            .await
            .map_err(|_| OpenUUError::Protocol("control send stream closed".into()))
    }

    /// Enqueue a hardware-encoded video frame in strict FIFO order on the caller thread (zero task-spawn race).
    pub fn try_send_video_frame(&self, frame: &VideoFrame) -> Result<()> {
        let queued = self.queue_video_frame(frame);
        if let Err(error) = self.video_in_tx.try_send(queued) {
            self.video_queue.note_completed(frame.window_id, error.into_inner().queue_id);
            return Err(OpenUUError::Protocol(
                "video send queue full or closed".into(),
            ));
        }
        Ok(())
    }

    /// Congestion-aware video frame submission for live interactive streaming:
    /// - Returns `0` when queued normally.
    /// - Returns `1` when a P-frame was dropped due to QUIC send-queue congestion (or while awaiting IDR recovery),
    ///   preventing multi-second bufferbloat and signaling the Host encoder to emit a fresh IDR & lower bitrate.
    pub fn submit_video_frame_realtime(
        self: &Arc<Self>,
        rt: &tokio::runtime::Runtime,
        frame: &VideoFrame,
    ) -> i32 {
        let win_id = frame.window_id;
        if frame.is_keyframe() {
            let queued = self.queue_video_frame(frame);
            if let Some(superseded_id) =
                note_keyframe_requested(&self.keyframe_recovery, win_id, queued.queue_id)
            {
                self.video_queue.note_completed(win_id, superseded_id);
            }
            match self.video_in_tx.try_send(queued.clone()) {
                Ok(()) => {
                    acknowledge_keyframe_sent(&self.keyframe_recovery, win_id, queued.queue_id);
                    0
                }
                Err(error) => {
                    mark_pframes_dropped(&self.keyframe_recovery, win_id, queued.queue_id);
                    if let Ok(mut set) = self.reset_on_next_idr_windows.lock() {
                        set.insert(win_id);
                    }
                    if matches!(error, mpsc::error::TrySendError::Closed(_)) {
                        self.video_queue.note_completed(win_id, queued.queue_id);
                        return 1;
                    }
                    self.schedule_keyframe_recovery(rt, queued);
                    0
                }
            }
        } else {
            if pframes_dropped(&self.keyframe_recovery, win_id) {
                let dropped_id = self.video_queue.note_skipped();
                mark_pframes_dropped(&self.keyframe_recovery, win_id, dropped_id);
                return 1;
            }
            let queued = self.queue_video_frame(frame);
            match self.video_in_tx.try_send(queued) {
                Ok(()) => 0,
                Err(error) => {
                    let queue_id = error.into_inner().queue_id;
                    self.video_queue.note_completed(win_id, queue_id);
                    mark_pframes_dropped(&self.keyframe_recovery, win_id, queue_id);
                    if let Ok(mut rst) = self.reset_on_next_idr_windows.lock() {
                        rst.insert(win_id);
                    }
                    1
                }
            }
        }
    }

    /// Send a hardware-encoded video frame over the dedicated unidirectional Video Stream.
    pub async fn send_video_frame(&self, frame: &VideoFrame) -> Result<()> {
        let queued = self.queue_video_frame(frame);
        if let Err(error) = self.video_in_tx.send(queued).await {
            self.video_queue.note_completed(frame.window_id, error.0.queue_id);
            return Err(OpenUUError::Protocol("video send stream closed".into()));
        }
        Ok(())
    }

    fn queue_video_frame(&self, frame: &VideoFrame) -> QueuedVideoFrame {
        QueuedVideoFrame {
            bytes: frame.encode_frame(),
            window_id: frame.window_id,
            queue_id: self.video_queue.note_enqueued(frame.window_id, Instant::now()),
        }
    }

    fn schedule_keyframe_recovery(
        self: &Arc<Self>,
        rt: &tokio::runtime::Runtime,
        queued: QueuedVideoFrame,
    ) {
        let window_id = queued.window_id;
        let (start_pump, superseded_id) = self
            .keyframe_recovery
            .lock()
            .map(|mut state| {
                let superseded_id = state.pending.insert(window_id, queued).map(|old| old.queue_id);
                (state.pumping.insert(window_id), superseded_id)
            })
            .unwrap_or((false, None));
        if let Some(superseded_id) = superseded_id {
            self.video_queue.note_completed(window_id, superseded_id);
        }
        if !start_pump {
            return;
        }

        let session = Arc::clone(self);
        rt.spawn(async move {
            loop {
                let next = {
                    let Ok(mut state) = session.keyframe_recovery.lock() else {
                        break;
                    };
                    let Some(next) = state.pending.remove(&window_id) else {
                        state.pumping.remove(&window_id);
                        break;
                    };
                    next
                };
                if let Err(error) = session.video_in_tx.send(next).await {
                    session
                        .video_queue
                        .note_completed(window_id, error.0.queue_id);
                    if let Ok(mut state) = session.keyframe_recovery.lock() {
                        state.pumping.remove(&window_id);
                    }
                    break;
                }
            }
        });
    }

    #[cfg(test)]
    fn acknowledge_keyframe_sent(&self, window_id: u32, queue_id: u64) {
        acknowledge_keyframe_sent(&self.keyframe_recovery, window_id, queue_id);
    }

    /// Enqueue an encoded audio frame in strict FIFO order on the caller thread.
    pub fn try_send_audio_frame(&self, frame: &AudioFrame) -> Result<()> {
        let encoded = frame.encode_frame()?;
        self.audio_in_tx
            .try_send(encoded)
            .map_err(|_| OpenUUError::Protocol("audio send queue full or closed".into()))
    }

    /// Send an encoded audio frame over the dedicated unidirectional Audio Stream (`0x02`).
    pub async fn send_audio_frame(&self, frame: &AudioFrame) -> Result<()> {
        let encoded = frame.encode_frame()?;
        self.audio_in_tx
            .send(encoded)
            .await
            .map_err(|_| OpenUUError::Protocol("audio send stream closed".into()))
    }

    /// Stream a local file over a dedicated unidirectional QUIC Blob Stream (`0x03`) without blocking video/control.
    pub async fn send_file_blob(
        &self,
        window_id: u32,
        x: f32,
        y: f32,
        blob_id: String,
        filename: String,
        local_path: PathBuf,
    ) -> Result<()> {
        const MAX_BLOB_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB
        let meta = std::fs::metadata(&local_path)
            .map_err(|e| OpenUUError::Protocol(format!("stat file failed: {e}")))?;
        let file_size = meta.len();
        if file_size > MAX_BLOB_BYTES {
            return Err(OpenUUError::Protocol(format!(
                "file exceeds 512 MiB limit: {file_size}"
            )));
        }
        let mut file = std::fs::File::open(&local_path)
            .map_err(|e| OpenUUError::Protocol(format!("open file failed: {e}")))?;

        let blob_bytes = blob_id.as_bytes();
        let name_bytes = filename.as_bytes();
        if blob_bytes.len() > u16::MAX as usize || name_bytes.len() > u16::MAX as usize {
            return Err(OpenUUError::Protocol("blob header too long".into()));
        }

        let mut stream = self.backend.open_uni().await?;
        let mut header =
            Vec::with_capacity(1 + 4 + 4 + 4 + 2 + blob_bytes.len() + 2 + name_bytes.len() + 8);
        header.push(StreamType::Blob as u8);
        header.extend_from_slice(&window_id.to_be_bytes());
        header.extend_from_slice(&x.to_be_bytes());
        header.extend_from_slice(&y.to_be_bytes());
        header.extend_from_slice(&(blob_bytes.len() as u16).to_be_bytes());
        header.extend_from_slice(blob_bytes);
        header.extend_from_slice(&(name_bytes.len() as u16).to_be_bytes());
        header.extend_from_slice(name_bytes);
        header.extend_from_slice(&file_size.to_be_bytes());
        stream.write_all(&header).await?;

        let mut buf = vec![0u8; 64 * 1024];
        let mut remaining = file_size;
        while remaining > 0 {
            let to_read = (remaining as usize).min(buf.len());
            let n = file
                .read(&mut buf[..to_read])
                .map_err(|e| OpenUUError::Protocol(format!("read file failed: {e}")))?;
            if n == 0 {
                break;
            }
            stream.write_all(&buf[..n]).await?;
            remaining -= n as u64;
        }
        stream.finish();
        Ok(())
    }

    pub fn close(&self) {
        self.video_queue.clear();
        if let Ok(mut guard) = self.webrtc_bridge.write() {
            if let Some(h) = guard.take() {
                h.shutdown();
            }
        }
        self.backend.close(0, b"session closed");
    }
}

pub struct IncomingChannels {
    pub control_rx: mpsc::Receiver<pb::ControlEnvelope>,
    pub video_rx: mpsc::Receiver<VideoFrame>,
    pub audio_rx: mpsc::Receiver<AudioFrame>,
}

/// Bind a QUIC Host server on `bind_addr`. When `0.0.0.0:port` is passed, automatically upgrades to a
/// dual-stack `[::]:port` UDP socket (`IPV6_V6ONLY = false`) when supported by the OS so Mainland China
/// native public IPv6 and LAN IPv4 both work simultaneously!
pub fn bind_host_endpoint(identity: &DeviceIdentity, bind_addr: SocketAddr) -> Result<Endpoint> {
    init_crypto();
    let (certs, key) = identity.rustls_cert_and_key();
    let mut server_crypto = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| OpenUUError::Crypto(format!("server tls config failed: {e}")))?;
    server_crypto.alpn_protocols = vec![ALPN_OPENUU.to_vec()];

    let quic_server_cfg = QuicServerConfig::try_from(server_crypto)
        .map_err(|e| OpenUUError::Crypto(format!("quic server config failed: {e}")))?;
    let mut server_config = quinn::ServerConfig::with_crypto(Arc::new(quic_server_cfg));
    server_config.transport_config(lan_transport_config());

    // Upgrade unspecified IPv4 `0.0.0.0:port` to dual-stack `[::]:port` if available.
    // IMPORTANT: If `[::]:port` fails with `AddrInUse`, propagate the error immediately instead of falling back
    // to `0.0.0.0:port` — on Windows Winsock, falling back would allow a second process to bind `0.0.0.0:port`
    // alongside an existing process's dual-stack `[::]:port` socket, causing split-brain UDP routing!
    if bind_addr.ip().is_unspecified() && bind_addr.is_ipv4() {
        match bind_dual_stack_udp(bind_addr.port()) {
            Ok(sock) => {
                let runtime = quinn::default_runtime()
                    .ok_or_else(|| OpenUUError::Protocol("no async runtime for quinn".into()))?;
                if let Ok(ep) = Endpoint::new(
                    EndpointConfig::default(),
                    Some(server_config.clone()),
                    sock,
                    runtime,
                ) {
                    return Ok(ep);
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                return Err(OpenUUError::Io(e));
            }
            Err(_) => {}
        }
    }

    let endpoint = Endpoint::server(server_config, bind_addr)?;
    Ok(endpoint)
}

fn bind_dual_stack_udp(port: u16) -> std::io::Result<UdpSocket> {
    let sock = socket2::Socket::new(
        socket2::Domain::IPV6,
        socket2::Type::DGRAM,
        Some(socket2::Protocol::UDP),
    )?;
    sock.set_only_v6(false)?;
    sock.set_nonblocking(true)?;
    let addr = SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port);
    sock.bind(&addr.into())?;
    Ok(sock.into())
}

/// Resolve a host string (`"192.168.1.5"`, `"240e:..."`, or DDNS `"home.example.com"`) + `port` into a `SocketAddr`.
pub async fn resolve_host_socket_addr(host: &str, port: u16) -> Result<SocketAddr> {
    let trimmed = host.trim();
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return Ok(SocketAddr::new(ip, port));
    }
    // Strip optional brackets around IPv6 literal `[240e:...]`
    if let Some(inner) = trimmed.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        if let Ok(ip) = inner.parse::<IpAddr>() {
            return Ok(SocketAddr::new(ip, port));
        }
    }
    let lookup_target = format!("{trimmed}:{port}");
    let mut addrs: Vec<SocketAddr> = tokio::net::lookup_host(&lookup_target)
        .await
        .map_err(|e| OpenUUError::Wan(format!("DNS resolve failed for {lookup_target}: {e}")))?
        .collect();
    if addrs.is_empty() {
        return Err(OpenUUError::Wan(format!(
            "no IP addresses resolved for {trimmed}"
        )));
    }
    // Prefer IPv6 global unicast or IPv4 cleanly
    addrs.sort_by_key(|a| if a.is_ipv6() { 0u8 } else { 1u8 });
    Ok(addrs[0])
}

/// Accept one incoming LAN/Direct Quinn Client connection with PIN verification.
pub async fn accept_client_session(
    endpoint: &Endpoint,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello)> {
    let limiter = PinRateLimiter::default();
    let (session, ch, hello, _peer_pk) =
        accept_client_session_guarded(endpoint, host_identity, expected_pin, &limiter).await?;
    Ok((session, ch, hello))
}

/// Accept one incoming LAN/Direct Quinn Client connection with brute-force rate limiting & cryptographic trust check.
pub async fn accept_client_session_guarded(
    endpoint: &Endpoint,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let incoming = endpoint
        .accept()
        .await
        .ok_or_else(|| OpenUUError::Protocol("host endpoint closed".into()))?;
    accept_quinn_incoming_handshake(incoming, host_identity, expected_pin, limiter).await
}

/// Complete the QUIC + OpenUU `Hello` handshake for an already-accepted Quinn `Incoming`.
/// Designed to run inside a spawned task so stalled or race-abandoned peers never block `endpoint.accept()`.
pub async fn accept_quinn_incoming_handshake(
    incoming: quinn::Incoming,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let conn = incoming.await.map_err(|e| {
        debug!("quinn incoming aborted before handshake: {e}");
        OpenUUError::PreHandshakeClosed(format!("{e}"))
    })?;
    let remote_ip_key = conn.remote_address().ip().to_string();
    let backend = SessionBackend::Quinn(conn);
    let mut guard = CloseOnDrop::new(backend);
    let (ctrl_tx, ctrl_rx) = match guard.backend() {
        SessionBackend::Quinn(c) => c.accept_bi().await.map_err(|e| {
            debug!("quinn connection closed before Hello stream: {e}");
            OpenUUError::PreHandshakeClosed(format!("{e}"))
        })?,
        SessionBackend::Iroh(_) => unreachable!(),
    };

    complete_host_handshake(
        guard.take(),
        BackendSendStream::Quinn(ctrl_tx),
        BackendRecvStream::Quinn(ctrl_rx),
        host_identity,
        expected_pin,
        limiter,
        &remote_ip_key,
    )
    .await
}

/// Accept one incoming WAN/P2P `iroh` Client connection with brute-force rate limiting & Ed25519 trust check.
pub async fn accept_iroh_session(
    endpoint: &iroh::Endpoint,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let incoming = endpoint
        .accept()
        .await
        .ok_or_else(|| OpenUUError::Wan("iroh endpoint closed".into()))?;
    accept_iroh_incoming_handshake(incoming, host_identity, expected_pin, limiter).await
}

/// Complete the Iroh QUIC + OpenUU `Hello` handshake for an already-accepted Iroh `Incoming`.
/// Designed to run inside a spawned task so stalled or race-abandoned peers never block `endpoint.accept()`.
pub async fn accept_iroh_incoming_handshake(
    incoming: iroh::endpoint::Incoming,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let conn = incoming.await.map_err(|e| {
        debug!("iroh incoming aborted before handshake: {e}");
        OpenUUError::PreHandshakeClosed(format!("{e}"))
    })?;
    let peer_key = conn.remote_id().to_string();
    let backend = SessionBackend::Iroh(conn);
    let mut guard = CloseOnDrop::new(backend);
    let (ctrl_tx, ctrl_rx) = match guard.backend() {
        SessionBackend::Iroh(c) => c.accept_bi().await.map_err(|e| {
            debug!("iroh connection closed before Hello stream: {e}");
            OpenUUError::PreHandshakeClosed(format!("{e}"))
        })?,
        SessionBackend::Quinn(_) => unreachable!(),
    };

    complete_host_handshake(
        guard.take(),
        BackendSendStream::Iroh(ctrl_tx),
        BackendRecvStream::Iroh(ctrl_rx),
        host_identity,
        expected_pin,
        limiter,
        &peer_key,
    )
    .await
}

struct CloseOnDrop {
    backend: Option<SessionBackend>,
    reason: &'static [u8],
}

impl CloseOnDrop {
    fn new(backend: SessionBackend) -> Self {
        Self {
            backend: Some(backend),
            reason: b"handshake aborted",
        }
    }

    fn backend(&self) -> &SessionBackend {
        self.backend.as_ref().expect("CloseOnDrop backend taken")
    }

    fn take(&mut self) -> SessionBackend {
        self.backend.take().expect("CloseOnDrop backend taken")
    }
}

impl Drop for CloseOnDrop {
    fn drop(&mut self) {
        if let Some(b) = self.backend.take() {
            b.close(0, self.reason);
        }
    }
}

async fn complete_host_handshake(
    backend: SessionBackend,
    mut ctrl_tx: BackendSendStream,
    mut ctrl_rx: BackendRecvStream,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
    rate_limit_key: &str,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let mut guard = CloseOnDrop::new(backend);
    if let Err(_wait_secs) = limiter.check_allowed(rate_limit_key) {
        let ack = pb::ControlEnvelope {
            seq: 1,
            payload: Some(pb::control_envelope::Payload::HelloAck(pb::HelloAck {
                accepted: false,
                reason: crate::wan::RATE_LIMIT_ERR.to_string(),
                device_id: String::new(),
                device_name: String::new(),
                os: String::new(),
                public_key: String::new(),
            })),
        };
        let _ = ctrl_tx.write_all(&encode_control(&ack)?).await;
        guard.take().close(2, b"rate limited");
        return Err(OpenUUError::PairingRejected(
            crate::wan::RATE_LIMIT_ERR.to_string(),
        ));
    }

    let first_env = read_control_frame(&mut ctrl_rx).await?;
    let hello = match first_env.payload {
        Some(pb::control_envelope::Payload::Hello(h)) => h,
        _ => {
            return Err(OpenUUError::Protocol(
                "expected Hello as first control message".into(),
            ))
        }
    };

    let verified_peer_key =
        verify_channel_auth_proof(&hello.public_key, &hello.device_id, guard.backend());

    let pin_ok = match expected_pin {
        None => true,
        Some(pin) => {
            let trusted = verified_peer_key
                .as_deref()
                .map(|pk| host_identity.is_trusted_authenticated(&hello.device_id, pk))
                .unwrap_or(false);
            trusted || (!pin.is_empty() && hello.pairing_pin == pin)
        }
    };

    let mut reject_reason = String::new();
    if !pin_ok {
        let (_failures, locked_secs) = limiter.record_failure(rate_limit_key);
        tokio::time::sleep(Duration::from_millis(300)).await;
        reject_reason = if locked_secs.is_some() {
            crate::wan::RATE_LIMIT_ERR.to_string()
        } else {
            crate::wan::UNIFIED_AUTH_OR_CODE_ERR.to_string()
        };
    } else {
        limiter.record_success(rate_limit_key);
    }

    let host_proof = if pin_ok {
        create_channel_auth_proof(host_identity, guard.backend())
    } else {
        String::new()
    };
    let ack = pb::ControlEnvelope {
        seq: 1,
        payload: Some(pb::control_envelope::Payload::HelloAck(pb::HelloAck {
            accepted: pin_ok,
            reason: reject_reason.clone(),
            device_id: if pin_ok {
                host_identity.device_id.clone()
            } else {
                String::new()
            },
            device_name: if pin_ok {
                host_identity.device_name.clone()
            } else {
                String::new()
            },
            os: if pin_ok {
                std::env::consts::OS.to_string()
            } else {
                String::new()
            },
            public_key: host_proof,
        })),
    };
    ctrl_tx.write_all(&encode_control(&ack)?).await?;

    if !pin_ok {
        guard.take().close(1, b"invalid pin");
        return Err(OpenUUError::PairingRejected(reject_reason));
    }

    let is_web_peer = hello.os.eq_ignore_ascii_case("web");
    let (session, channels) = spawn_session_loops(
        guard.take(), ctrl_tx, ctrl_rx, is_web_peer, true, verified_peer_key.clone(),
    );
    Ok((session, channels, hello, verified_peer_key))
}

/// Phase 1 dialed QUIC transport (Direct Quinn or Iroh) that has finished TLS/path setup
/// but has NOT opened the control stream or sent an application-level `Hello`.
///
/// Dropping this handle without calling [`PendingClientTransport::handshake`] immediately closes
/// the underlying QUIC connection with reason `"race lost"`, so losing Happy-Eyeballs race candidates
/// never establish or replace an active session on the Host.
pub struct PendingClientTransport {
    backend: Option<SessionBackend>,
    host_cert_fp: Option<String>,
    host_endpoint_id: Option<String>,
}

impl PendingClientTransport {
    pub fn link_telemetry(&self) -> Option<LinkTelemetry> {
        self.backend.as_ref().map(|b| b.link_telemetry())
    }

    pub fn host_cert_fingerprint(&self) -> Option<&str> {
        self.host_cert_fp.as_deref()
    }

    pub fn host_endpoint_id(&self) -> Option<&str> {
        self.host_endpoint_id.as_deref()
    }

    pub fn close(mut self) {
        if let Some(backend) = self.backend.take() {
            backend.close(0, b"cancelled");
        }
    }

    /// Phase 2: Open the control bidirectional stream and perform `Hello` / `HelloAck`
    /// authentication on this single winning transport.
    pub async fn handshake(
        mut self,
        client_identity: &DeviceIdentity,
        pairing_pin: &str,
    ) -> Result<(
        Arc<PeerSession>,
        IncomingChannels,
        pb::HelloAck,
        Option<String>,
        Option<String>,
    )> {
        let backend = self
            .backend
            .take()
            .ok_or_else(|| OpenUUError::Protocol("pending transport already consumed".into()))?;
        let host_cert_fp = self.host_cert_fp.take();
        let fallback_ep_id = self.host_endpoint_id.take();

        let mut guard = CloseOnDrop::new(backend);
        let (ctrl_tx, ctrl_rx) = match guard.backend() {
            SessionBackend::Quinn(c) => {
                let (tx, rx) = c.open_bi().await?;
                (BackendSendStream::Quinn(tx), BackendRecvStream::Quinn(rx))
            }
            SessionBackend::Iroh(c) => {
                let (tx, rx) = c
                    .open_bi()
                    .await
                    .map_err(|e| OpenUUError::Wan(format!("iroh open_bi failed: {e}")))?;
                (BackendSendStream::Iroh(tx), BackendRecvStream::Iroh(rx))
            }
        };

        let (session, channels, ack, verified_host_pk) = complete_client_handshake(
            guard.take(),
            ctrl_tx,
            ctrl_rx,
            client_identity,
            pairing_pin,
        )
        .await?;

        Ok((
            session,
            channels,
            ack,
            host_cert_fp,
            fallback_ep_id.or(verified_host_pk),
        ))
    }
}

impl Drop for PendingClientTransport {
    fn drop(&mut self) {
        if let Some(backend) = self.backend.take() {
            backend.close(0, b"race lost");
        }
    }
}

pub fn format_iroh_tunnel_ready_step(telemetry: &LinkTelemetry) -> String {
    let mode_zh = match telemetry.mode {
        LinkMode::Lan => "局域网直连",
        LinkMode::WanDirect => "P2P 直连",
        LinkMode::WanRelay => "加密中继",
    };
    if telemetry.rtt_ms > 0 {
        format!(
            "网络隧道已打通（{mode_zh} · {}ms），正在校验访问密码与设备身份...",
            telemetry.rtt_ms
        )
    } else {
        format!("网络隧道已打通（{mode_zh}），正在校验访问密码与设备身份...")
    }
}

/// Phase 1: Dial a direct QUIC (`ip:port`) transport without sending `Hello`.
pub async fn dial_host_pinned(
    host_addr: SocketAddr,
    expected_cert_fingerprint: Option<String>,
) -> Result<PendingClientTransport> {
    init_crypto();
    let verifier = PinnedOrTofuVerifier {
        expected_fingerprint: expected_cert_fingerprint,
    };
    let mut client_crypto = rustls::ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth();
    client_crypto.alpn_protocols = vec![ALPN_OPENUU.to_vec()];

    let quic_client_cfg = QuicClientConfig::try_from(client_crypto)
        .map_err(|e| OpenUUError::Crypto(format!("quic client config failed: {e}")))?;
    let mut client_config = quinn::ClientConfig::new(Arc::new(quic_client_cfg));
    let transport_cfg = if is_lan_or_private_ip(host_addr.ip()) {
        lan_transport_config()
    } else {
        wan_transport_config()
    };
    client_config.transport_config(transport_cfg);

    let bind_addr: SocketAddr = if host_addr.is_ipv4() {
        "0.0.0.0:0".parse().unwrap()
    } else {
        "[::]:0".parse().unwrap()
    };
    let mut endpoint = Endpoint::client(bind_addr)?;
    endpoint.set_default_client_config(client_config);

    let conn = endpoint.connect(host_addr, "openuu.local")?.await?;
    let host_cert_fp = extract_quinn_peer_cert_fingerprint(&conn);
    Ok(PendingClientTransport {
        backend: Some(SessionBackend::Quinn(conn)),
        host_cert_fp,
        host_endpoint_id: None,
    })
}

/// Connect to a OpenUU Host over direct QUIC (`ip:port`) and perform the Hello handshake.
pub async fn connect_to_host(
    client_identity: &DeviceIdentity,
    host_addr: SocketAddr,
    pairing_pin: &str,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::HelloAck)> {
    let (session, ch, ack, _fp, _pk) =
        connect_to_host_pinned(client_identity, host_addr, pairing_pin, None).await?;
    Ok((session, ch, ack))
}

/// Connect to a OpenUU Host over direct QUIC (`ip:port`), optionally enforcing expected TLS cert fingerprint.
pub async fn connect_to_host_pinned(
    client_identity: &DeviceIdentity,
    host_addr: SocketAddr,
    pairing_pin: &str,
    expected_cert_fingerprint: Option<String>,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    Option<String>,
    Option<String>,
)> {
    let pending = dial_host_pinned(host_addr, expected_cert_fingerprint).await?;
    pending.handshake(client_identity, pairing_pin).await
}

/// Phase 1: Dial an `iroh` P2P/Relay transport without sending `Hello`.
pub async fn dial_iroh_with_progress<F>(
    endpoint: &iroh::Endpoint,
    target_addr: EndpointAddr,
    mut on_step: F,
) -> Result<PendingClientTransport>
where
    F: FnMut(&str),
{
    let direct_cnt = target_addr.ip_addrs().count();
    let ipv6_cnt = target_addr.ip_addrs().filter(|sa| sa.is_ipv6()).count();
    let relay_cnt = target_addr.relay_urls().count();

    let initial_msg = if direct_cnt > 0 && relay_cnt > 0 {
        if ipv6_cnt > 0 {
            format!(
                "正在并发发起 IPv6 / UDP 打洞（{direct_cnt} 个候选地址）与中继保底握手..."
            )
        } else {
            format!("正在并发发起 P2P 打洞（{direct_cnt} 个候选地址）与加密中继握手...")
        }
    } else if direct_cnt > 0 {
        format!("正在向 {direct_cnt} 个候选直连地址发起 UDP / IPv6 穿透...")
    } else {
        "正在通过加密中继节点寻呼远端主机...".to_string()
    };
    on_step(&initial_msg);

    let connect_fut = endpoint.connect(target_addr, ALPN_OPENUU);
    tokio::pin!(connect_fut);

    let checkpoints: &[(u64, &str)] = &[
        (2500, "正在穿透双端路由器 NAT 防火墙，协商最优低延迟路径..."),
        (
            6000,
            "直连打洞响应较慢，正在并行等待加密中继通道兜底握手（已用时 6s）...",
        ),
        (
            11000,
            "跨网链路延迟较高，仍在持续重试握手中（已用时 11s）...",
        ),
        (
            16500,
            "仍在等待远端主机响应（16s / 22s 超时保护，请确认被控端在线）...",
        ),
    ];
    let started = std::time::Instant::now();
    let mut next_cp = 0usize;

    let conn = loop {
        if next_cp < checkpoints.len() {
            let (target_ms, msg) = checkpoints[next_cp];
            let target_dur = Duration::from_millis(target_ms);
            let wait_dur = target_dur.saturating_sub(started.elapsed());
            tokio::select! {
                biased;
                res = &mut connect_fut => {
                    break res.map_err(|e| OpenUUError::Wan(format!("iroh P2P/Relay connect failed: {e}")))?;
                }
                _ = tokio::time::sleep(wait_dur) => {
                    on_step(msg);
                    next_cp += 1;
                }
            }
        } else {
            break connect_fut
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh P2P/Relay connect failed: {e}")))?;
        }
    };

    let host_endpoint_id = conn.remote_id().to_string();
    Ok(PendingClientTransport {
        backend: Some(SessionBackend::Iroh(conn)),
        host_cert_fp: None,
        host_endpoint_id: Some(host_endpoint_id),
    })
}

/// Connect to a remote OpenUU Host over `iroh` (P2P IPv6/UDP hole-punching + HK/n0 Relay fallback).
pub async fn connect_via_iroh(
    endpoint: &iroh::Endpoint,
    client_identity: &DeviceIdentity,
    target_addr: EndpointAddr,
    pairing_pin: &str,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    String,
)> {
    connect_via_iroh_with_progress(endpoint, client_identity, target_addr, pairing_pin, |_| {}).await
}

/// Same as [`connect_via_iroh`], emitting real-time step descriptions as NAT hole-punching,
/// relay fallback, and TLS channel-bound `Hello` authentication progress.
pub async fn connect_via_iroh_with_progress<F>(
    endpoint: &iroh::Endpoint,
    client_identity: &DeviceIdentity,
    target_addr: EndpointAddr,
    pairing_pin: &str,
    mut on_step: F,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    String,
)>
where
    F: FnMut(&str),
{
    let pending = dial_iroh_with_progress(endpoint, target_addr, &mut on_step).await?;
    if let Some(telemetry) = pending.link_telemetry() {
        on_step(&format_iroh_tunnel_ready_step(&telemetry));
    }
    let host_endpoint_id = pending.host_endpoint_id().unwrap_or_default().to_string();
    let (session, channels, ack, _cert_fp, verified_pk) =
        pending.handshake(client_identity, pairing_pin).await?;

    Ok((
        session,
        channels,
        ack,
        verified_pk.unwrap_or(host_endpoint_id),
    ))
}

async fn complete_client_handshake(
    backend: SessionBackend,
    mut ctrl_tx: BackendSendStream,
    mut ctrl_rx: BackendRecvStream,
    client_identity: &DeviceIdentity,
    pairing_pin: &str,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    Option<String>,
)> {
    let mut guard = CloseOnDrop::new(backend);
    let client_proof = create_channel_auth_proof(client_identity, guard.backend());
    let hello = pb::ControlEnvelope {
        seq: 1,
        payload: Some(pb::control_envelope::Payload::Hello(pb::Hello {
            protocol_version: PROTOCOL_VERSION,
            device_id: client_identity.device_id.clone(),
            device_name: client_identity.device_name.clone(),
            os: std::env::consts::OS.to_string(),
            pairing_pin: pairing_pin.to_string(),
            public_key: client_proof,
        })),
    };
    ctrl_tx.write_all(&encode_control(&hello)?).await?;

    let ack_env = read_control_frame(&mut ctrl_rx).await?;
    let ack = match ack_env.payload {
        Some(pb::control_envelope::Payload::HelloAck(a)) => a,
        _ => {
            return Err(OpenUUError::Protocol(
                "expected HelloAck from host".into(),
            ))
        }
    };

    if !ack.accepted {
        return Err(OpenUUError::PairingRejected(ack.reason));
    }

    let verified_host_pk = verify_channel_auth_proof(&ack.public_key, &ack.device_id, guard.backend());
    let (session, channels) = spawn_session_loops(
        guard.take(), ctrl_tx, ctrl_rx, false, false, verified_host_pk.clone(),
    );
    Ok((session, channels, ack, verified_host_pk))
}

fn spawn_session_loops(
    backend: SessionBackend,
    mut control_tx: BackendSendStream,
    mut control_rx: BackendRecvStream,
    is_web_host_peer: bool,
    is_host: bool,
    authenticated_peer_key: Option<String>,
) -> (Arc<PeerSession>, IncomingChannels) {
    let (ctrl_out_tx, ctrl_out_rx) = mpsc::channel::<pb::ControlEnvelope>(256);
    let (vid_out_tx, vid_out_rx) = mpsc::channel::<VideoFrame>(48);
    let (aud_out_tx, aud_out_rx) = mpsc::channel::<AudioFrame>(96);
    let (ctrl_in_tx, mut ctrl_in_rx) = mpsc::channel::<(Bytes, bool)>(512);
    let (vid_in_tx, mut vid_in_rx) = mpsc::channel::<QueuedVideoFrame>(12);
    let (aud_in_tx, mut aud_in_rx) = mpsc::channel::<Bytes>(96);
    let reset_on_next_idr_windows = Arc::new(std::sync::Mutex::new(std::collections::HashSet::<u32>::new()));
    let keyframe_recovery = Arc::new(std::sync::Mutex::new(KeyframeRecovery::default()));
    let webrtc_bridge: Arc<std::sync::RwLock<Option<WebRtcBridgeHandle>>> =
        Arc::new(std::sync::RwLock::new(None));
    let webrtc_hold_until: Arc<std::sync::Mutex<Option<Instant>>> = Arc::new(
        std::sync::Mutex::new(if is_web_host_peer {
            Some(Instant::now() + Duration::from_millis(1600))
        } else {
            None
        }),
    );
    let video_queue = Arc::new(VideoQueueTracker::default());

    // Dedicated signaling relay forwarder -> routes `WebRtcSignal` strictly over the QUIC/Iroh control stream
    let (signal_in_tx, mut signal_in_rx) = mpsc::channel::<Bytes>(64);
    let ctrl_in_tx_for_sig = ctrl_in_tx.clone();
    tokio::spawn(async move {
        while let Some(framed) = signal_in_rx.recv().await {
            if ctrl_in_tx_for_sig.send((framed, true)).await.is_err() {
                break;
            }
        }
    });

    // Control stream writer (routes normal control envelopes over WebRTC P2P when open; keeps signaling & fallback on QUIC)
    let bridge_for_ctrl_tx = Arc::clone(&webrtc_bridge);
    tokio::spawn(async move {
        while let Some((framed, force_quic)) = ctrl_in_rx.recv().await {
            if !force_quic && framed.len() > 4 {
                let sent_via_webrtc = bridge_for_ctrl_tx
                    .read()
                    .ok()
                    .and_then(|g| {
                        g.as_ref()
                            .map(|h| h.try_send_control_payload(framed.slice(4..)))
                    })
                    .unwrap_or(false);
                if sent_via_webrtc {
                    continue;
                }
            }
            if control_tx.write_all(&framed).await.is_err() {
                break;
            }
        }
    });

    // Video stream writer: prefers WebRTC P2P DataChannel when open (0 relay bandwidth for browsers!),
    // respects the brief P2P priority race window, and falls back seamlessly to per-window QUIC streams.
    let backend_video_tx = backend.clone();
    let reset_idr_writer = Arc::clone(&reset_on_next_idr_windows);
    let keyframe_recovery_writer = Arc::clone(&keyframe_recovery);
    let bridge_for_video_tx = Arc::clone(&webrtc_bridge);
    let hold_for_video_tx = Arc::clone(&webrtc_hold_until);
    let video_queue_writer = Arc::clone(&video_queue);
    let route_keyframe_ctrl_tx = ctrl_out_tx.downgrade();
    let route_keyframe_is_host = is_host;
    tokio::spawn(async move {
        let mut video_streams: std::collections::HashMap<u32, BackendSendStream> =
            std::collections::HashMap::new();
        let mut batch: Vec<QueuedVideoFrame> = Vec::with_capacity(16);
        let mut gop_gate = VideoGopGate::default();
        let mut route_state = VideoRouteState::default();
        while let Some(first) = vid_in_rx.recv().await {
            batch.clear();
            batch.push(first);
            while let Ok(next) = vid_in_rx.try_recv() {
                batch.push(next);
            }
            let len = batch.len();
            let mut reset_windows: std::collections::HashSet<u32> =
                std::collections::HashSet::new();
            for i in 0..len {
                let entry = &batch[i];
                let frame_bytes = &entry.bytes;
                let win_id = entry.window_id;
                if frame_bytes.len() < 7 {
                    video_queue_writer.note_completed(win_id, entry.queue_id);
                    continue;
                }
                let is_idr = (frame_bytes[1] & 0x01) != 0;
                let latest_requested =
                    latest_requested_keyframe(&keyframe_recovery_writer, win_id);
                if !gop_gate.should_send(win_id, entry.queue_id, is_idr, latest_requested) {
                    video_queue_writer.note_completed(win_id, entry.queue_id);
                    continue;
                }
                let win_slice = &frame_bytes[3..7];
                if i + 1 < len {
                    let superseded_by_idr = batch[(i + 1)..].iter().any(|later| {
                        later.window_id == win_id
                            && later.bytes.len() >= 7
                            && (later.bytes[1] & 0x01) != 0
                            && &later.bytes[3..7] == win_slice
                    });
                    if superseded_by_idr {
                        reset_windows.insert(win_id);
                        video_queue_writer.note_completed(win_id, entry.queue_id);
                        continue;
                    }
                }

                let webrtc_available = bridge_for_video_tx
                    .read()
                    .ok()
                    .and_then(|g| g.as_ref().map(|h| h.is_media_ready()))
                    .unwrap_or(false);
                if !is_idr && !route_state.can_send_pframe(win_id, webrtc_available) {
                    mark_route_recovery_needed(
                        &mut gop_gate,
                        &keyframe_recovery_writer,
                        &reset_idr_writer,
                        win_id,
                        entry.queue_id,
                    );
                    if route_keyframe_is_host {
                        start_route_keyframe_retry(
                            route_keyframe_ctrl_tx.clone(),
                            Arc::clone(&keyframe_recovery_writer),
                            win_id,
                        );
                    }
                    video_queue_writer.note_completed(win_id, entry.queue_id);
                    continue;
                }

                let try_webrtc =
                    route_state.should_try_webrtc(win_id, is_idr, webrtc_available);
                if try_webrtc {
                    let sent_webrtc = bridge_for_video_tx
                        .read()
                        .ok()
                        .and_then(|g| {
                            g.as_ref()
                                .map(|h| h.try_send_media(DC_KIND_VIDEO, frame_bytes.clone()))
                        })
                        .unwrap_or(false);
                    if sent_webrtc {
                        route_state.note_sent(win_id, VideoSendRoute::WebRtc);
                        if is_idr {
                            gop_gate.note_idr_sent(win_id, entry.queue_id);
                            acknowledge_keyframe_sent(
                                &keyframe_recovery_writer,
                                win_id,
                                entry.queue_id,
                            );
                        }
                        video_queue_writer.note_completed(win_id, entry.queue_id);
                        continue;
                    }
                    if !is_idr {
                        mark_route_recovery_needed(
                            &mut gop_gate,
                            &keyframe_recovery_writer,
                            &reset_idr_writer,
                            win_id,
                            entry.queue_id,
                        );
                        if route_keyframe_is_host {
                            start_route_keyframe_retry(
                                route_keyframe_ctrl_tx.clone(),
                                Arc::clone(&keyframe_recovery_writer),
                                win_id,
                            );
                        }
                        video_queue_writer.note_completed(win_id, entry.queue_id);
                        continue;
                    }
                }

                // Scheme B P2P priority window: while browser is racing WebRTC ICE (~1.5s), avoid flooding
                // `iroh-relay` with initial video frames before direct UDP opens.
                let hold_rem = hold_for_video_tx
                    .lock()
                    .ok()
                    .and_then(|g| *g)
                    .map(|until| until.saturating_duration_since(Instant::now()))
                    .unwrap_or(Duration::ZERO);
                let current_is_quic =
                    route_state.active(win_id) == Some(VideoSendRoute::Quic);
                if !hold_rem.is_zero() && !(current_is_quic && !try_webrtc) {
                    if !is_idr {
                        mark_route_recovery_needed(
                            &mut gop_gate,
                            &keyframe_recovery_writer,
                            &reset_idr_writer,
                            win_id,
                            entry.queue_id,
                        );
                        if route_keyframe_is_host {
                            start_route_keyframe_retry(
                                route_keyframe_ctrl_tx.clone(),
                                Arc::clone(&keyframe_recovery_writer),
                                win_id,
                            );
                        }
                        video_queue_writer.note_completed(win_id, entry.queue_id);
                        continue;
                    }
                    // Brief yield for IDR to catch an imminent P2P open without stalling
                    tokio::time::sleep(hold_rem.min(Duration::from_millis(120))).await;
                    let sent_webrtc = bridge_for_video_tx
                        .read()
                        .ok()
                        .and_then(|g| {
                            g.as_ref()
                                .map(|h| h.try_send_media(DC_KIND_VIDEO, frame_bytes.clone()))
                        })
                        .unwrap_or(false);
                    if sent_webrtc {
                        route_state.note_sent(win_id, VideoSendRoute::WebRtc);
                        if is_idr {
                            gop_gate.note_idr_sent(win_id, entry.queue_id);
                            acknowledge_keyframe_sent(
                                &keyframe_recovery_writer,
                                win_id,
                                entry.queue_id,
                            );
                        }
                        video_queue_writer.note_completed(win_id, entry.queue_id);
                        continue;
                    }
                    let still_holding = hold_for_video_tx
                        .lock()
                        .ok()
                        .and_then(|g| *g)
                        .map(|until| Instant::now() < until)
                        .unwrap_or(false);
                    if still_holding {
                        mark_route_recovery_needed(
                            &mut gop_gate,
                            &keyframe_recovery_writer,
                            &reset_idr_writer,
                            win_id,
                            entry.queue_id,
                        );
                        if route_keyframe_is_host {
                            start_route_keyframe_retry(
                                route_keyframe_ctrl_tx.clone(),
                                Arc::clone(&keyframe_recovery_writer),
                                win_id,
                            );
                        }
                        video_queue_writer.note_completed(win_id, entry.queue_id);
                        continue;
                    }
                }

                if is_idr && route_state.needs_quic_stream_reset(win_id) {
                    reset_windows.insert(win_id);
                }

                if is_idr {
                    let should_reset = reset_idr_writer
                        .lock()
                        .ok()
                        .map(|mut set| set.remove(&win_id))
                        .unwrap_or(false);
                    if should_reset {
                        reset_windows.insert(win_id);
                    }
                }
                if reset_windows.remove(&win_id) {
                    if let Some(mut old_stream) = video_streams.remove(&win_id) {
                        old_stream.reset_zero();
                    }
                }
                if !video_streams.contains_key(&win_id) {
                    match backend_video_tx.open_uni().await {
                        Ok(mut s) => {
                            if s.write_all(&[StreamType::Video as u8]).await.is_err() {
                                video_queue_writer.note_completed(win_id, entry.queue_id);
                                break;
                            }
                            video_streams.insert(win_id, s);
                        }
                        Err(_) => {
                            video_queue_writer.note_completed(win_id, entry.queue_id);
                            break;
                        }
                    }
                }
                if let Some(s) = video_streams.get_mut(&win_id) {
                    let write_timeout = if is_idr {
                        Duration::from_millis(4000)
                    } else {
                        Duration::from_millis(2500)
                    };
                    match tokio::time::timeout(write_timeout, s.write_all(frame_bytes)).await {
                        Ok(Ok(())) => {
                            route_state.note_sent(win_id, VideoSendRoute::Quic);
                            if is_idr {
                                gop_gate.note_idr_sent(win_id, entry.queue_id);
                                acknowledge_keyframe_sent(
                                    &keyframe_recovery_writer,
                                    win_id,
                                    entry.queue_id,
                                );
                            }
                        }
                        Ok(Err(_)) => {
                            video_streams.remove(&win_id);
                            gop_gate.wait_for_next_idr(win_id, entry.queue_id);
                            mark_pframes_dropped(
                                &keyframe_recovery_writer,
                                win_id,
                                entry.queue_id,
                            );
                            if let Ok(mut rst) = reset_idr_writer.lock() {
                                rst.insert(win_id);
                            }
                        }
                        Err(_) => {
                            // Stream stalled under severe WAN/relay congestion: reset clogged stream
                            // and drop subsequent P-frames until a fresh IDR arrives on a clean stream.
                            if let Some(mut clogged) = video_streams.remove(&win_id) {
                                clogged.reset_zero();
                            }
                            gop_gate.wait_for_next_idr(win_id, entry.queue_id);
                            mark_pframes_dropped(
                                &keyframe_recovery_writer,
                                win_id,
                                entry.queue_id,
                            );
                            if let Ok(mut rst) = reset_idr_writer.lock() {
                                rst.insert(win_id);
                            }
                        }
                    }
                }
                video_queue_writer.note_completed(win_id, entry.queue_id);
            }
            for entry in &batch {
                video_queue_writer.note_completed(entry.window_id, entry.queue_id);
            }
        }
        video_queue_writer.clear();
    });

    // Audio stream writer: prefers WebRTC P2P DataChannel when open, falls back to QUIC stream (`0x02`).
    let backend_audio_tx = backend.clone();
    let bridge_for_audio_tx = Arc::clone(&webrtc_bridge);
    let hold_for_audio_tx = Arc::clone(&webrtc_hold_until);
    tokio::spawn(async move {
        let mut audio_stream: Option<BackendSendStream> = None;
        let mut batch: Vec<Bytes> = Vec::with_capacity(16);
        while let Some(first) = aud_in_rx.recv().await {
            batch.clear();
            batch.push(first);
            while let Ok(next) = aud_in_rx.try_recv() {
                batch.push(next);
            }
            if batch.len() > 14 {
                if let Some(mut old_stream) = audio_stream.take() {
                    old_stream.reset_zero();
                }
                let keep_from = batch.len() - 8;
                let mut trimmed: Vec<Bytes> = Vec::with_capacity(9);
                for (idx, pkt) in batch.iter().enumerate() {
                    let is_cfg = pkt.len() >= 2 && (pkt[1] & AUDIO_FLAG_CONFIG) != 0;
                    if is_cfg || idx >= keep_from {
                        trimmed.push(pkt.clone());
                    }
                }
                batch = trimmed;
            }
            for frame_bytes in &batch {
                let sent_webrtc = bridge_for_audio_tx
                    .read()
                    .ok()
                    .and_then(|g| g.as_ref().map(|h| h.try_send_media(DC_KIND_AUDIO, frame_bytes.clone())))
                    .unwrap_or(false);
                if sent_webrtc {
                    continue;
                }
                let is_cfg = frame_bytes.len() >= 2 && (frame_bytes[1] & AUDIO_FLAG_CONFIG) != 0;
                let holding = hold_for_audio_tx
                    .lock()
                    .ok()
                    .and_then(|g| *g)
                    .map(|until| Instant::now() < until)
                    .unwrap_or(false);
                if holding && !is_cfg {
                    continue;
                }
                if audio_stream.is_none() {
                    match backend_audio_tx.open_uni().await {
                        Ok(mut s) => {
                            if s.write_all(&[StreamType::Audio as u8]).await.is_err() {
                                break;
                            }
                            audio_stream = Some(s);
                        }
                        Err(_) => break,
                    }
                }
                if let Some(s) = audio_stream.as_mut() {
                    if s.write_all(frame_bytes).await.is_err() {
                        audio_stream = None;
                    }
                }
            }
        }
    });

    // Control stream reader (intercepts internal `WebRtcSignal` upgrades transparently for all Hosts)
    let ctrl_out_tx_blob = ctrl_out_tx.clone();
    let bridge_for_ctrl_rx = Arc::clone(&webrtc_bridge);
    let hold_for_ctrl_rx = Arc::clone(&webrtc_hold_until);
    let pending_ice_buf: Arc<std::sync::Mutex<Vec<String>>> =
        Arc::new(std::sync::Mutex::new(Vec::new()));
    tokio::spawn(async move {
        loop {
            match read_control_frame(&mut control_rx).await {
                Ok(env) => {
                    if let Some(pb::control_envelope::Payload::WebrtcSignal(sig)) = &env.payload {
                        match pb::web_rtc_signal::Kind::try_from(sig.kind) {
                            Ok(pb::web_rtc_signal::Kind::Offer) => {
                                if let Ok(mut h) = hold_for_ctrl_rx.lock() {
                                    *h = Some(Instant::now() + Duration::from_millis(1800));
                                }
                                if let Ok(mut g) = bridge_for_ctrl_rx.write() {
                                    if let Some(old) = g.take() {
                                        old.shutdown();
                                    }
                                }
                                if let Ok(mut ice) = pending_ice_buf.lock() {
                                    ice.clear();
                                }
                                let offer_sdp = sig.sdp_or_candidate.clone();
                                let sig_tx = signal_in_tx.clone();
                                let host_tx = ctrl_out_tx.clone();
                                let bridge_slot = Arc::clone(&bridge_for_ctrl_rx);
                                let hold_slot = Arc::clone(&hold_for_ctrl_rx);
                                let ice_buf = Arc::clone(&pending_ice_buf);
                                let enable_stun = !cfg!(test);
                                tokio::spawn(async move {
                                    match accept_browser_webrtc_offer(
                                        &offer_sdp,
                                        sig_tx,
                                        host_tx,
                                        enable_stun,
                                    )
                                    .await
                                    {
                                        Ok((handle, _answer)) => {
                                            if let Ok(mut pending) = ice_buf.lock() {
                                                for cand in pending.drain(..) {
                                                    handle.add_remote_ice_candidate(cand);
                                                }
                                            }
                                            if let Ok(mut g) = bridge_slot.write() {
                                                *g = Some(handle);
                                            }
                                        }
                                        Err(e) => {
                                            warn!("Host WebRTC offer acceptance failed (staying on iroh): {e}");
                                            if let Ok(mut h) = hold_slot.lock() {
                                                *h = None;
                                            }
                                        }
                                    }
                                });
                            }
                            Ok(pb::web_rtc_signal::Kind::IceCandidate) => {
                                let cand = sig.sdp_or_candidate.clone();
                                let forwarded = bridge_for_ctrl_rx
                                    .read()
                                    .ok()
                                    .and_then(|g| {
                                        g.as_ref().map(|h| {
                                            h.add_remote_ice_candidate(cand.clone());
                                            true
                                        })
                                    })
                                    .unwrap_or(false);
                                if !forwarded {
                                    if let Ok(mut pending) = pending_ice_buf.lock() {
                                        if pending.len() < 32 {
                                            pending.push(cand);
                                        }
                                    }
                                }
                            }
                            Ok(pb::web_rtc_signal::Kind::UpgradeReady) => {
                                if let Ok(mut h) = hold_for_ctrl_rx.lock() {
                                    *h = None;
                                }
                            }
                            Ok(pb::web_rtc_signal::Kind::FallbackRelay) => {
                                if let Ok(mut h) = hold_for_ctrl_rx.lock() {
                                    *h = None;
                                }
                                if let Ok(mut g) = bridge_for_ctrl_rx.write() {
                                    if let Some(old) = g.take() {
                                        old.shutdown();
                                    }
                                }
                            }
                            _ => {
                                // Client side receiving Answer / UpgradeReady passes through to consumer
                                if ctrl_out_tx.send(env).await.is_err() {
                                    break;
                                }
                            }
                        }
                        continue;
                    }
                    if ctrl_out_tx.send(env).await.is_err() {
                        break;
                    }
                }
                Err(e) => {
                    debug!("control stream ended: {e}");
                    break;
                }
            }
        }
        // Tear down WebRTC bridge immediately when control stream closes
        if let Ok(mut g) = bridge_for_ctrl_rx.write() {
            if let Some(h) = g.take() {
                h.shutdown();
            }
        }
    });

    // Unidirectional streams acceptor (Video / Audio / Blob)
    let backend_uni = backend.clone();
    tokio::spawn(async move {
        loop {
            match backend_uni.accept_uni().await {
                Ok(mut stream) => {
                    let vid_tx = vid_out_tx.clone();
                    let aud_tx = aud_out_tx.clone();
                    let ctrl_tx_for_blob = ctrl_out_tx_blob.clone();
                    tokio::spawn(async move {
                        let mut tag = [0u8; 1];
                        if stream.read_exact(&mut tag).await.is_err() {
                            return;
                        }
                        match StreamType::try_from(tag[0]) {
                            Ok(StreamType::Video) => {
                                read_video_stream_loop(&mut stream, &vid_tx).await;
                            }
                            Ok(StreamType::Audio) => {
                                read_audio_stream_loop(&mut stream, &aud_tx).await;
                            }
                            Ok(StreamType::Blob) => {
                                read_blob_stream(&mut stream, &ctrl_tx_for_blob).await;
                            }
                            Err(e) => warn!("{e}"),
                        }
                    });
                }
                Err(e) => {
                    debug!("uni stream accept ended: {e}");
                    break;
                }
            }
        }
    });

    let session = Arc::new(PeerSession {
        backend,
        is_host,
        authenticated_peer_key,
        webrtc_bridge,
        control_in_tx: ctrl_in_tx,
        video_in_tx: vid_in_tx,
        audio_in_tx: aud_in_tx,
        video_queue,
        reset_on_next_idr_windows,
        keyframe_recovery,
    });

    (
        session,
        IncomingChannels {
            control_rx: ctrl_out_rx,
            video_rx: vid_out_rx,
            audio_rx: aud_out_rx,
        },
    )
}

async fn read_blob_stream(
    stream: &mut BackendRecvStream,
    ctrl_tx: &mpsc::Sender<pb::ControlEnvelope>,
) {
    const MAX_BLOB_BYTES: u64 = 512 * 1024 * 1024;
    let mut fixed = [0u8; 14];
    if stream.read_exact(&mut fixed).await.is_err() {
        return;
    }
    let window_id = u32::from_be_bytes([fixed[0], fixed[1], fixed[2], fixed[3]]);
    let x = f32::from_be_bytes([fixed[4], fixed[5], fixed[6], fixed[7]]);
    let y = f32::from_be_bytes([fixed[8], fixed[9], fixed[10], fixed[11]]);
    let blob_id_len = u16::from_be_bytes([fixed[12], fixed[13]]) as usize;
    let mut blob_id_buf = vec![0u8; blob_id_len];
    if stream.read_exact(&mut blob_id_buf).await.is_err() {
        return;
    }
    let blob_id = String::from_utf8_lossy(&blob_id_buf).to_string();

    let mut name_len_buf = [0u8; 2];
    if stream.read_exact(&mut name_len_buf).await.is_err() {
        return;
    }
    let name_len = u16::from_be_bytes(name_len_buf) as usize;
    let mut name_buf = vec![0u8; name_len];
    if stream.read_exact(&mut name_buf).await.is_err() {
        return;
    }
    let raw_name = String::from_utf8_lossy(&name_buf).to_string();

    let mut size_buf = [0u8; 8];
    if stream.read_exact(&mut size_buf).await.is_err() {
        return;
    }
    let file_size = u64::from_be_bytes(size_buf);
    if file_size > MAX_BLOB_BYTES {
        warn!("incoming blob exceeds 512 MiB limit: {file_size}");
        return;
    }

    let safe_blob_id: String = blob_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(64)
        .collect();
    let safe_blob_id = if safe_blob_id.is_empty() {
        "blob".to_string()
    } else {
        safe_blob_id
    };
    let safe_filename = std::path::Path::new(&raw_name)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty() && *s != "." && *s != "..")
        .unwrap_or("file.bin")
        .to_string();

    let inbox_dir = crate::identity::default_cache_dir()
        .join("openuu-inbox")
        .join(&safe_blob_id);
    if std::fs::create_dir_all(&inbox_dir).is_err() {
        return;
    }
    let part_path = inbox_dir.join(format!(".{safe_filename}.part"));
    let dest_path = inbox_dir.join(&safe_filename);
    let Ok(mut out_file) = std::fs::File::create(&part_path) else {
        return;
    };

    // Notify local UI immediately with file metadata before streaming body bytes.
    let _ = ctrl_tx
        .send(pb::ControlEnvelope {
            seq: 0,
            payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
                window_id,
                x,
                y,
                blob_id: blob_id.clone(),
                filename: safe_filename.clone(),
                total_bytes: file_size,
                received_bytes: 0,
                state: 1, // STARTED
            })),
        })
        .await;

    let mut buf = vec![0u8; 64 * 1024];
    let mut remaining = file_size;
    let mut last_progress_emit = Instant::now();
    let mut failed = false;
    while remaining > 0 {
        if is_blob_cancelled(&blob_id) || is_blob_cancelled(&safe_blob_id) {
            stream.stop_zero();
            failed = true;
            break;
        }
        let to_read = (remaining as usize).min(buf.len());
        match stream.read_chunk(&mut buf[..to_read]).await {
            Ok(Some(n)) if n > 0 => {
                if out_file.write_all(&buf[..n]).is_err() {
                    failed = true;
                    break;
                }
                remaining -= n as u64;
                if remaining > 0 && last_progress_emit.elapsed() >= Duration::from_millis(100) {
                    last_progress_emit = Instant::now();
                    let _ = ctrl_tx
                        .send(pb::ControlEnvelope {
                            seq: 0,
                            payload: Some(pb::control_envelope::Payload::FileDrop(
                                pb::FileDropAction {
                                    window_id,
                                    x,
                                    y,
                                    blob_id: blob_id.clone(),
                                    filename: safe_filename.clone(),
                                    total_bytes: file_size,
                                    received_bytes: file_size - remaining,
                                    state: 2, // PROGRESS
                                },
                            )),
                        })
                        .await;
                }
            }
            _ => {
                failed = true;
                break;
            }
        }
    }

    let _ = out_file.flush();
    drop(out_file);

    if failed || is_blob_cancelled(&blob_id) || is_blob_cancelled(&safe_blob_id) {
        let _ = std::fs::remove_dir_all(&inbox_dir);
        let _ = ctrl_tx
            .send(pb::ControlEnvelope {
                seq: 0,
                payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
                    window_id,
                    x,
                    y,
                    blob_id,
                    filename: safe_filename,
                    total_bytes: file_size,
                    received_bytes: file_size.saturating_sub(remaining),
                    state: 3, // FAILED / CANCELLED
                })),
            })
            .await;
        return;
    }

    if std::fs::rename(&part_path, &dest_path).is_err() {
        let _ = std::fs::remove_dir_all(&inbox_dir);
        let _ = ctrl_tx
            .send(pb::ControlEnvelope {
                seq: 0,
                payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
                    window_id,
                    x,
                    y,
                    blob_id,
                    filename: safe_filename,
                    total_bytes: file_size,
                    received_bytes: file_size,
                    state: 3, // FAILED
                })),
            })
            .await;
        return;
    }

    let saved_path = dest_path.to_string_lossy().to_string();
    let env = pb::ControlEnvelope {
        seq: 0,
        payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
            window_id,
            x,
            y,
            blob_id,
            filename: saved_path,
            total_bytes: file_size,
            received_bytes: file_size,
            state: 0, // COMPLETED
        })),
    };
    let _ = ctrl_tx.send(env).await;
}

async fn read_control_frame(stream: &mut BackendRecvStream) -> Result<pb::ControlEnvelope> {
    let mut len_buf = [0u8; 4];
    stream.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > MAX_CONTROL_FRAME_LEN {
        return Err(OpenUUError::Protocol(format!(
            "incoming control frame exceeds limit: {len}"
        )));
    }
    let mut payload = vec![0u8; len];
    stream.read_exact(&mut payload).await?;
    decode_control_payload(&payload)
}

async fn read_video_stream_loop(stream: &mut BackendRecvStream, tx: &mpsc::Sender<VideoFrame>) {
    let mut header = [0u8; VIDEO_HEADER_LEN];
    loop {
        if stream.read_exact(&mut header).await.is_err() {
            break;
        }
        let Ok((codec, flags, window_id, timestamp_us, width, height, payload_len)) =
            VideoFrame::decode_header(&header)
        else {
            warn!("corrupt video frame header");
            break;
        };
        let mut payload = vec![0u8; payload_len];
        if stream.read_exact(&mut payload).await.is_err() {
            break;
        }
        let frame = VideoFrame {
            codec,
            flags,
            window_id,
            timestamp_us,
            width,
            height,
            payload: Bytes::from(payload),
        };
        if tx.send(frame).await.is_err() {
            break;
        }
    }
}

async fn read_audio_stream_loop(stream: &mut BackendRecvStream, tx: &mpsc::Sender<AudioFrame>) {
    let mut header = [0u8; AUDIO_HEADER_LEN];
    loop {
        if stream.read_exact(&mut header).await.is_err() {
            break;
        }
        let Ok((codec, flags, channels, sample_rate, timestamp_us, payload_len)) =
            AudioFrame::decode_header(&header)
        else {
            warn!("corrupt audio frame header");
            break;
        };
        let mut payload = vec![0u8; payload_len];
        if stream.read_exact(&mut payload).await.is_err() {
            break;
        }
        let frame = AudioFrame {
            codec,
            flags,
            channels,
            sample_rate,
            timestamp_us,
            payload: Bytes::from(payload),
        };
        if tx.send(frame).await.is_err() {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn video_queue_keeps_oldest_frame_when_newer_submission_is_rejected() {
        let queue = VideoQueueTracker::default();
        let start = Instant::now();
        let old_id = queue.note_enqueued(7, start);
        let rejected_id = queue.note_enqueued(7, start + Duration::from_millis(50));
        queue.note_completed(7, rejected_id);
        let snapshot = queue.snapshot(start + Duration::from_millis(150));
        assert_eq!(snapshot.queued_frames, 1);
        assert_eq!(snapshot.oldest_frame_age_ms, 150);
        queue.note_completed(7, old_id);
        assert_eq!(
            queue.snapshot(start + Duration::from_millis(150)).queued_frames,
            0
        );
        assert!(queue.snapshot(Instant::now()).windows.iter().any(|w| w.window_id == 7));
        assert!(queue
            .snapshot(Instant::now() + VIDEO_QUEUE_RECOVERY_GRACE + Duration::from_secs(1))
            .windows
            .is_empty());
        let oldest_id = queue.note_enqueued(8, start);
        let mut latest_id = oldest_id;
        for _ in 0..VIDEO_QUEUE_MAX_FRAMES_PER_WINDOW {
            let queued_id = queue.note_enqueued(8, start + Duration::from_millis(50));
            assert!(queued_id > latest_id);
            latest_id = queued_id;
        }
        assert_eq!(
            queue.snapshot(start + Duration::from_millis(200)).oldest_frame_age_ms,
            200
        );
        queue.note_completed(8, oldest_id);
        assert_eq!(
            queue.snapshot(start + Duration::from_millis(200)).oldest_frame_age_ms,
            150
        );
    }
    use super::*;
    use crate::identity::TrustedPeer;
    use crate::protocol::{AudioCodec, VideoCodec, VIDEO_FLAG_KEYFRAME};
    use crate::wan::{bind_iroh_endpoint, OpenUUTicket};

    #[tokio::test]
    async fn loopback_quic_handshake_control_and_video() {
        let host_id = DeviceIdentity::ephemeral("Host-Mac").unwrap();
        let client_id = DeviceIdentity::ephemeral("Client-Mac").unwrap();
        let pin = "123456";

        let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
        let addr = endpoint.local_addr().unwrap();

        let host_task = tokio::spawn(async move {
            accept_client_session(&endpoint, &host_id, Some(pin))
                .await
                .unwrap()
        });

        let (client_session, mut client_ch, ack) =
            connect_to_host(&client_id, addr, pin).await.unwrap();
        assert!(ack.accepted);
        assert_eq!(ack.device_name, "Host-Mac");

        let (host_session, mut host_ch, hello) = host_task.await.unwrap();
        assert_eq!(hello.device_name, "Client-Mac");

        client_session
            .control_in_tx
            .send((Bytes::from_static(&[0, 0, 0, 3, 0xfa, 0x07, 0]), true))
            .await
            .unwrap();
        let unknown = host_ch.control_rx.recv().await.unwrap();
        assert!(unknown.payload.is_none());

        let text_env = pb::ControlEnvelope {
            seq: 2,
            payload: Some(pb::control_envelope::Payload::TextCommit(
                pb::TextCommitEvent {
                    window_id: 99,
                    text: "局域网微信同步测试".to_string(),
                },
            )),
        };
        client_session.send_control(&text_env).await.unwrap();
        let received_env = host_ch.control_rx.recv().await.unwrap();
        assert_eq!(received_env, text_env);

        let sample_frame = VideoFrame {
            codec: VideoCodec::Hevc,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 99,
            timestamp_us: 1_000_000,
            width: 1440,
            height: 900,
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF]),
        };
        host_session.send_video_frame(&sample_frame).await.unwrap();
        let received_frame = client_ch.video_rx.recv().await.unwrap();
        assert_eq!(received_frame, sample_frame);

        for flags in [VIDEO_FLAG_KEYFRAME, VIDEO_FLAG_KEYFRAME | 0x04] {
            let software_frame = VideoFrame {
                codec: VideoCodec::Vp9,
                flags,
                payload: Bytes::from_static(&[0x05, 0xa0, 0x03, 0x84, 0x82, 0x49, 0x83]),
                ..sample_frame.clone()
            };
            host_session.send_video_frame(&software_frame).await.unwrap();
            assert_eq!(client_ch.video_rx.recv().await.unwrap(), software_frame);
        }

        let sample_audio = AudioFrame {
            codec: AudioCodec::AacLc,
            flags: 0,
            channels: 2,
            sample_rate: 48_000,
            timestamp_us: 1_021_333,
            payload: Bytes::from_static(&[0x21, 0x10, 0x04, 0x60]),
        };
        host_session.send_audio_frame(&sample_audio).await.unwrap();
        let received_audio = client_ch.audio_rx.recv().await.unwrap();
        assert_eq!(received_audio, sample_audio);

        client_session.close();
        host_session.close();
    }

    #[tokio::test]
    async fn loopback_iroh_p2p_and_passwordless_trusted_reconnect() {
        let mut host_id = DeviceIdentity::ephemeral("HK-Remote-Host").unwrap();
        let client_id = DeviceIdentity::ephemeral("Mainland-Client").unwrap();
        let pin = "AB89XY23";

        // Pre-trust client's Ed25519 EndpointId on Host so empty PIN reconnect succeeds!
        host_id
            .trust_peer(TrustedPeer {
                device_id: client_id.device_id.clone(),
                device_name: client_id.device_name.clone(),
                cert_fingerprint: String::new(),
                endpoint_id: client_id.endpoint_id_str(),
                device_code: client_id.device_code.clone(),
                last_relay_url: String::new(),
                last_ticket: String::new(),
                last_connected_ms: 1,
            })
            .unwrap();

        let host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
        let client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();

        let ticket = OpenUUTicket::from_endpoint(&host_ep, &host_id, 0);
        let encoded_ticket = ticket.encode().unwrap();
        let decoded_ticket = OpenUUTicket::decode(&encoded_ticket).unwrap();
        let target_addr = decoded_ticket.to_endpoint_addr(&[]).unwrap();

        let limiter = PinRateLimiter::default();
        let host_ep_clone = host_ep.clone();
        let host_task = tokio::spawn(async move {
            accept_iroh_session(&host_ep_clone, &host_id, Some(pin), &limiter)
                .await
                .unwrap()
        });

        // Connect with EMPTY PIN because Client's Ed25519 EndpointId is already trusted!
        let (client_sess, mut client_ch, ack, verified_host_pk) =
            connect_via_iroh(&client_ep, &client_id, target_addr, "")
                .await
                .unwrap();
        assert!(ack.accepted);
        assert_eq!(verified_host_pk, host_ep.id().to_string());

        let (host_sess, _host_ch, hello, verified_client_pk) = host_task.await.unwrap();
        assert_eq!(hello.device_name, "Mainland-Client");
        assert_eq!(verified_client_pk.as_deref(), Some(client_ep.id().to_string().as_str()));

        // Verify HEVC video frame streaming over Iroh QUIC stream
        let frame = VideoFrame {
            codec: VideoCodec::Hevc,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 7,
            timestamp_us: 88_000,
            width: 1280,
            height: 800,
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x40, 0x01]),
        };
        host_sess.send_video_frame(&frame).await.unwrap();
        let recv = client_ch.video_rx.recv().await.unwrap();
        assert_eq!(recv, frame);

        client_sess.close();
        host_sess.close();
        host_ep.close().await;
        client_ep.close().await;
    }

    #[tokio::test]
    async fn two_phase_race_loser_drop_never_triggers_host_session() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        for direct_wins in [true, false] {
            let host_id = DeviceIdentity::ephemeral("DualPath-Host").unwrap();
            let client_id = DeviceIdentity::ephemeral("DualPath-Client").unwrap();
            let pin = "742913";

            let quinn_ep = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
            let quinn_addr = quinn_ep.local_addr().unwrap();
            let iroh_host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
            let iroh_client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();
            let iroh_target = OpenUUTicket::from_endpoint(&iroh_host_ep, &host_id, 0)
                .to_endpoint_addr(&[])
                .unwrap();

            let completed_sessions = Arc::new(AtomicUsize::new(0));
            let pre_handshake_closed = Arc::new(AtomicUsize::new(0));
            let limiter = PinRateLimiter::default();

            let (host_sess_tx, mut host_sess_rx) = mpsc::channel(4);

            // Spawn Host LAN Quinn concurrent acceptor
            let q_ep = quinn_ep.clone();
            let q_id = host_id.clone();
            let q_lim = limiter.clone();
            let q_done = Arc::clone(&completed_sessions);
            let q_pre = Arc::clone(&pre_handshake_closed);
            let q_tx = host_sess_tx.clone();
            let q_task = tokio::spawn(async move {
                if let Some(inc) = q_ep.accept().await {
                    match accept_quinn_incoming_handshake(inc, &q_id, Some(pin), &q_lim).await {
                        Ok((sess, ch, _hello, _pk)) => {
                            q_done.fetch_add(1, Ordering::SeqCst);
                            let _ = q_tx.send((sess, ch)).await;
                        }
                        Err(OpenUUError::PreHandshakeClosed(_)) => {
                            q_pre.fetch_add(1, Ordering::SeqCst);
                        }
                        Err(e) => panic!("unexpected quinn accept error: {e}"),
                    }
                }
            });

            // Spawn Host WAN Iroh concurrent acceptor
            let i_ep = iroh_host_ep.clone();
            let i_id = host_id.clone();
            let i_lim = limiter.clone();
            let i_done = Arc::clone(&completed_sessions);
            let i_pre = Arc::clone(&pre_handshake_closed);
            let i_tx = host_sess_tx.clone();
            let i_task = tokio::spawn(async move {
                if let Some(inc) = i_ep.accept().await {
                    match accept_iroh_incoming_handshake(inc, &i_id, Some(pin), &i_lim).await {
                        Ok((sess, ch, _hello, _pk)) => {
                            i_done.fetch_add(1, Ordering::SeqCst);
                            let _ = i_tx.send((sess, ch)).await;
                        }
                        Err(OpenUUError::PreHandshakeClosed(_)) => {
                            i_pre.fetch_add(1, Ordering::SeqCst);
                        }
                        Err(e) => panic!("unexpected iroh accept error: {e}"),
                    }
                }
            });

            // Force worst-case simultaneous arrival: BOTH Phase 1 transports connect completely
            // BEFORE either one starts Phase 2 (`Hello`).
            let (direct_pending, iroh_pending) = tokio::join!(
                dial_host_pinned(quinn_addr, None),
                dial_iroh_with_progress(&iroh_client_ep, iroh_target, |_| {}),
            );
            let direct_pending = direct_pending.expect("direct Phase 1 dial must succeed");
            let iroh_pending = iroh_pending.expect("iroh Phase 1 dial must succeed");

            // Drop the loser first (mirroring `race_set.shutdown().await`), then handshake winner.
            let winner = if direct_wins {
                drop(iroh_pending);
                direct_pending
            } else {
                drop(direct_pending);
                iroh_pending
            };

            let (client_sess, _client_ch, ack, _fp, _pk) =
                winner.handshake(&client_id, pin).await.unwrap();
            assert!(ack.accepted);

            let (host_sess, mut host_ch) =
                tokio::time::timeout(Duration::from_secs(3), host_sess_rx.recv())
                    .await
                    .expect("host must accept winning session")
                    .unwrap();

            tokio::time::timeout(Duration::from_secs(3), q_task)
                .await
                .unwrap()
                .unwrap();
            tokio::time::timeout(Duration::from_secs(3), i_task)
                .await
                .unwrap()
                .unwrap();

            assert_eq!(
                completed_sessions.load(Ordering::SeqCst),
                1,
                "exactly one session must complete Hello when direct_wins={direct_wins}"
            );
            assert_eq!(
                pre_handshake_closed.load(Ordering::SeqCst),
                1,
                "dropped race loser must resolve cleanly as PreHandshakeClosed when direct_wins={direct_wins}"
            );

            // Prove winning session remains healthy and passes control frames
            let ping = pb::ControlEnvelope {
                seq: 7,
                payload: Some(pb::control_envelope::Payload::TextCommit(
                    pb::TextCommitEvent {
                        window_id: 1,
                        text: format!("winner-direct-{direct_wins}"),
                    },
                )),
            };
            client_sess.send_control(&ping).await.unwrap();
            let got = tokio::time::timeout(Duration::from_secs(2), host_ch.control_rx.recv())
                .await
                .unwrap()
                .unwrap();
            assert_eq!(got, ping);

            client_sess.close();
            host_sess.close();
            quinn_ep.close(0u32.into(), b"test done");
            iroh_host_ep.close().await;
            iroh_client_ep.close().await;
        }
    }

    #[tokio::test]
    async fn peer_session_transparent_webrtc_upgrade_and_fallback() {
        use crate::webrtc_p2p::{
            chunk_dc_message, ChunkReassembler, DC_KIND_CONTROL, DC_KIND_VIDEO, DC_LABEL_CONTROL,
            DC_LABEL_MEDIA,
        };
        use str0m::net::{Protocol, Receive};
        use str0m::{Candidate, Event, Input, Output, RtcConfig};

        let host_id = DeviceIdentity::ephemeral("WebHost-Mac").unwrap();
        let client_id = DeviceIdentity::ephemeral("WebBrowser-Client").unwrap();
        let pin = "888666";

        let host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
        let client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();
        let target_addr = OpenUUTicket::from_endpoint(&host_ep, &host_id, 0)
            .to_endpoint_addr(&[])
            .unwrap();

        let limiter = PinRateLimiter::default();
        let host_ep_clone = host_ep.clone();
        let host_task = tokio::spawn(async move {
            accept_iroh_session(&host_ep_clone, &host_id, Some(pin), &limiter)
                .await
                .unwrap()
        });

        let (client_sess, mut client_ch, ack, _) =
            connect_via_iroh(&client_ep, &client_id, target_addr, pin)
                .await
                .unwrap();
        assert!(ack.accepted);
        let (host_sess, mut host_ch, _hello, _) = host_task.await.unwrap();

        // Browser creates str0m WebRTC offer with "openuu-ctrl" + "openuu-media"
        let browser_sock = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let browser_addr = browser_sock.local_addr().unwrap();
        let mut browser_rtc = RtcConfig::new()
            .set_crypto_provider(Arc::new(str0m::crypto::from_feature_flags()))
            .build(Instant::now());
        browser_rtc.add_local_candidate(Candidate::host(browser_addr, Protocol::Udp).unwrap());
        let mut api = browser_rtc.sdp_api();
        let c_ctrl = api.add_channel(DC_LABEL_CONTROL.to_string());
        let c_media = api.add_channel(DC_LABEL_MEDIA.to_string());
        let (offer, pending) = api.apply().unwrap();

        // Send WebRtcSignal::Offer over the iroh control stream
        client_sess
            .send_control(&pb::ControlEnvelope {
                seq: 10,
                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                    pb::WebRtcSignal {
                        kind: pb::web_rtc_signal::Kind::Offer as i32,
                        sdp_or_candidate: offer.to_sdp_string(),
                        mid: String::new(),
                        mline_index: 0,
                    },
                )),
            })
            .await
            .unwrap();

        // Receive Host's WebRtcSignal::Answer over iroh control stream
        let ans_env = tokio::time::timeout(Duration::from_secs(4), client_ch.control_rx.recv())
            .await
            .unwrap()
            .unwrap();
        let answer_sdp = match ans_env.payload {
            Some(pb::control_envelope::Payload::WebrtcSignal(sig)) => {
                assert_eq!(sig.kind, pb::web_rtc_signal::Kind::Answer as i32);
                sig.sdp_or_candidate
            }
            other => panic!("expected WebRtcSignal::Answer, got {other:?}"),
        };
        let answer = str0m::change::SdpAnswer::from_sdp_string(&answer_sdp).unwrap();
        browser_rtc.sdp_api().accept_answer(pending, answer).unwrap();

        // Pump browser WebRTC until P2P opens, then prove Host video goes over WebRTC (NOT iroh!)
        let mut media_reasm = ChunkReassembler::default();
        let mut got_p2p_video = None;
        let mut sent_p2p_frame = false;
        let mut sent_p2p_ctrl = false;
        let mut ctrl_open = false;
        let mut media_open = false;
        let mut buf = vec![0u8; 2048];

        let p2p_frame = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 501,
            timestamp_us: 123_456,
            width: 1280,
            height: 720,
            payload: Bytes::from(vec![0x55u8; 32 * 1024]),
        };

        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline && got_p2p_video.is_none() {
            let timeout = loop {
                match browser_rtc.poll_output().unwrap() {
                    Output::Timeout(t) => break t,
                    Output::Transmit(tx) => {
                        let _ = browser_sock.send_to(&tx.contents, tx.destination).await;
                    }
                    Output::Event(Event::ChannelOpen(cid, _)) => {
                        if cid == c_ctrl {
                            ctrl_open = true;
                        }
                        if cid == c_media {
                            media_open = true;
                        }
                    }
                    Output::Event(Event::ChannelData(cd)) => {
                        if cd.id == c_media {
                            if let Some((DC_KIND_VIDEO, full)) = media_reasm.push(&cd.data) {
                                got_p2p_video = Some(full);
                            }
                        }
                    }
                    _ => {}
                }
            };

            if ctrl_open && !sent_p2p_ctrl {
                sent_p2p_ctrl = true;
                let tc = pb::ControlEnvelope {
                    seq: 20,
                    payload: Some(pb::control_envelope::Payload::TextCommit(
                        pb::TextCommitEvent {
                            window_id: 501,
                            text: "升级成功".to_string(),
                        },
                    )),
                };
                let framed = encode_control(&tc).unwrap();
                let chunks = chunk_dc_message(DC_KIND_CONTROL, 1, &framed[4..]);
                let mut ch = browser_rtc.channel(c_ctrl).unwrap();
                for c in chunks {
                    assert!(ch.write(true, &c).unwrap());
                }
                continue;
            }

            if media_open && host_sess.is_webrtc_p2p_active() && !sent_p2p_frame {
                sent_p2p_frame = true;
                host_sess.send_video_frame(&p2p_frame).await.unwrap();
            }

            let wait = timeout
                .saturating_duration_since(Instant::now())
                .max(Duration::from_millis(1))
                .min(Duration::from_millis(20));
            match tokio::time::timeout(wait, browser_sock.recv_from(&mut buf)).await {
                Ok(Ok((n, source))) => {
                    if let Ok(r) = Receive::new(Protocol::Udp, source, browser_addr, &buf[..n]) {
                        let inp = Input::Receive(Instant::now(), r);
                        if browser_rtc.accepts(&inp) {
                            browser_rtc.handle_input(inp).unwrap();
                        }
                    }
                }
                _ => {
                    browser_rtc
                        .handle_input(Input::Timeout(Instant::now()))
                        .unwrap();
                }
            }
        }

        // Verify Host received TextCommit over WebRTC control channel
        let host_got = tokio::time::timeout(Duration::from_secs(2), host_ch.control_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            host_got.payload,
            Some(pb::control_envelope::Payload::TextCommit(
                pb::TextCommitEvent {
                    window_id: 501,
                    text: "升级成功".to_string(),
                }
            ))
        );

        // Verify Browser received video over WebRTC P2P, and ZERO frames leaked onto iroh QUIC video_rx!
        assert_eq!(got_p2p_video.unwrap(), p2p_frame.encode_frame().as_ref());
        assert!(
            client_ch.video_rx.try_recv().is_err(),
            "video frame must travel over WebRTC P2P, not iroh fallback"
        );

        // Now send FallbackRelay -> Host tears down WebRTC and immediately resumes video on iroh!
        client_sess
            .send_control(&pb::ControlEnvelope {
                seq: 21,
                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                    pb::WebRtcSignal {
                        kind: pb::web_rtc_signal::Kind::FallbackRelay as i32,
                        sdp_or_candidate: String::new(),
                        mid: String::new(),
                        mline_index: 0,
                    },
                )),
            })
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(!host_sess.is_webrtc_p2p_active());

        let fallback_frame = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 501,
            timestamp_us: 222_222,
            width: 1280,
            height: 720,
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x65, 0x88]),
        };
        host_sess.send_video_frame(&fallback_frame).await.unwrap();
        let recv_fallback = tokio::time::timeout(Duration::from_secs(3), client_ch.video_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(recv_fallback, fallback_frame);

        client_sess.close();
        host_sess.close();
        host_ep.close().await;
        client_ep.close().await;
    }

    #[test]
    fn realtime_submit_rejections_keep_tracker_tokens_stable() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let (client_session, host_session) = rt.block_on(async {
            let host_id = DeviceIdentity::ephemeral("Queue-Host").unwrap();
            let client_id = DeviceIdentity::ephemeral("Queue-Client").unwrap();
            let pin = "319475";
            let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
            let addr = endpoint.local_addr().unwrap();
            let host_task = tokio::spawn(async move {
                accept_client_session(&endpoint, &host_id, Some(pin))
                    .await
                    .unwrap()
            });
            let (client_session, _client_ch, ack) =
                connect_to_host(&client_id, addr, pin).await.unwrap();
            assert!(ack.accepted);
            let (host_session, _host_ch, _hello) = host_task.await.unwrap();
            (client_session, host_session)
        });

        let (control_tx, _control_rx) = mpsc::channel::<(Bytes, bool)>(4);
        let (video_tx, mut video_rx) = mpsc::channel::<QueuedVideoFrame>(1);
        let (audio_tx, _audio_rx) = mpsc::channel::<Bytes>(4);
        let tracker = Arc::new(VideoQueueTracker::default());
        let session = Arc::new(PeerSession {
            backend: host_session.backend.clone(),
            is_host: true,
            authenticated_peer_key: None,
            webrtc_bridge: Arc::new(std::sync::RwLock::new(None)),
            control_in_tx: control_tx,
            video_in_tx: video_tx,
            audio_in_tx: audio_tx,
            video_queue: Arc::clone(&tracker),
            reset_on_next_idr_windows: Arc::new(std::sync::Mutex::new(Default::default())),
            keyframe_recovery: Arc::new(std::sync::Mutex::new(KeyframeRecovery::default())),
        });

        let window_frame = |window_id: u32, keyframe: bool| VideoFrame {
            codec: VideoCodec::H264,
            flags: if keyframe { VIDEO_FLAG_KEYFRAME } else { 0 },
            window_id,
            timestamp_us: 1,
            width: 640,
            height: 360,
            payload: Bytes::from_static(&[0, 0, 0, 1, 0x65]),
        };
        let frame = |keyframe: bool| window_frame(70, keyframe);

        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            0
        );
        assert_eq!(session.video_queue_snapshot().queued_frames, 1);

        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            1
        );
        assert_eq!(session.video_queue_snapshot().queued_frames, 1);
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            1
        );
        assert_eq!(session.video_queue_snapshot().queued_frames, 1);
        assert!(pframes_dropped(&session.keyframe_recovery, 70));

        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(true)),
            0
        );
        let after_background_idr = session.video_queue_snapshot().queued_frames;
        assert_eq!(after_background_idr, 2);
        let before_gated_p = session.video_queue_snapshot().queued_frames;
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            1
        );
        assert_eq!(
            session.video_queue_snapshot().queued_frames,
            before_gated_p
        );
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(true)),
            0
        );
        assert_eq!(
            session.video_queue_snapshot().queued_frames,
            after_background_idr
        );

        rt.block_on(async {
            video_rx.recv().await.expect("pending P-frame must be dequeued");
            for _ in 0..20 {
                tokio::task::yield_now().await;
                if !session
                    .keyframe_recovery
                    .lock()
                    .map(|state| state.pumping.contains(&70))
                    .unwrap_or(false)
                {
                    break;
                }
            }
        });
        let pending_idr = loop {
            if let Ok(entry) = video_rx.try_recv() {
                break entry;
            }
            rt.block_on(async {
                tokio::time::sleep(Duration::from_millis(5)).await;
            });
        };
        assert_eq!(pending_idr.window_id, 70);
        assert!(pframes_dropped(&session.keyframe_recovery, 70));
        session.acknowledge_keyframe_sent(70, pending_idr.queue_id);
        assert!(!pframes_dropped(&session.keyframe_recovery, 70));
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            0
        );
        let accepted_p = video_rx.try_recv().expect("acknowledged IDR must release P frames");
        assert_eq!(accepted_p.window_id, 70);
        drop(accepted_p);
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(true)),
            0
        );
        let immediate_idr = video_rx.try_recv().expect("immediate IDR must enter the queue");
        drop(immediate_idr);
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            0
        );
        let p_after_immediate_idr = video_rx.try_recv().expect("P frame after IDR must enter FIFO");
        assert_eq!(p_after_immediate_idr.window_id, 70);
        drop(p_after_immediate_idr);

        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(false)),
            0
        );
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &window_frame(71, true)),
            0
        );
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &window_frame(72, true)),
            0
        );
        let pumping = session.keyframe_recovery.lock().unwrap();
        assert!(pumping.pumping.contains(&71));
        assert!(pumping.pumping.contains(&72));
        drop(pumping);

        drop(video_rx);
        let before_closed = session.video_queue_snapshot().queued_frames;
        assert_eq!(
            session.submit_video_frame_realtime(&rt, &frame(true)),
            1
        );
        assert_eq!(
            session.video_queue_snapshot().queued_frames,
            before_closed
        );

        client_session.close();
        host_session.close();
    }

    #[test]
    fn pframe_dropped_during_pending_idr_requires_new_idr() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let (client_session, host_session) = rt.block_on(async {
            let host_id = DeviceIdentity::ephemeral("Gop-Host").unwrap();
            let client_id = DeviceIdentity::ephemeral("Gop-Client").unwrap();
            let pin = "319476";
            let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
            let addr = endpoint.local_addr().unwrap();
            let host_task = tokio::spawn(async move {
                accept_client_session(&endpoint, &host_id, Some(pin))
                    .await
                    .unwrap()
            });
            let (client_session, _client_ch, ack) =
                connect_to_host(&client_id, addr, pin).await.unwrap();
            assert!(ack.accepted);
            let (host_session, _host_ch, _hello) = host_task.await.unwrap();
            (client_session, host_session)
        });

        let (control_tx, _control_rx) = mpsc::channel::<(Bytes, bool)>(4);
        let (video_tx, mut video_rx) = mpsc::channel::<QueuedVideoFrame>(1);
        let (audio_tx, _audio_rx) = mpsc::channel::<Bytes>(4);
        let tracker = Arc::new(VideoQueueTracker::default());
        let session = Arc::new(PeerSession {
            backend: host_session.backend.clone(),
            is_host: true,
            authenticated_peer_key: None,
            webrtc_bridge: Arc::new(std::sync::RwLock::new(None)),
            control_in_tx: control_tx,
            video_in_tx: video_tx,
            audio_in_tx: audio_tx,
            video_queue: Arc::clone(&tracker),
            reset_on_next_idr_windows: Arc::new(std::sync::Mutex::new(Default::default())),
            keyframe_recovery: Arc::new(std::sync::Mutex::new(KeyframeRecovery::default())),
        });

        let frame = |keyframe: bool| VideoFrame {
            codec: VideoCodec::H264,
            flags: if keyframe { VIDEO_FLAG_KEYFRAME } else { 0 },
            window_id: 80,
            timestamp_us: 1,
            width: 640,
            height: 360,
            payload: Bytes::from_static(&[0, 0, 0, 1, 0x65]),
        };

        // P0 占满发送队列，P1 触发门禁，IDR2 进入延迟恢复槽。
        assert_eq!(session.submit_video_frame_realtime(&rt, &frame(false)), 0);
        assert_eq!(session.submit_video_frame_realtime(&rt, &frame(false)), 1);
        assert!(pframes_dropped(&session.keyframe_recovery, 80));
        assert_eq!(session.submit_video_frame_realtime(&rt, &frame(true)), 0);

        // P3 发生在 IDR2 已排队等待恢复之后；必须使 IDR2 无法解除门禁。
        assert_eq!(session.submit_video_frame_realtime(&rt, &frame(false)), 1);

        let first_p = rt.block_on(async { video_rx.recv().await.unwrap() });
        session.video_queue.note_completed(80, first_p.queue_id);
        drop(first_p);

        let pending_idr = rt.block_on(async { video_rx.recv().await.unwrap() });
        assert!(pending_idr.bytes[1] & 0x01 != 0);
        session.acknowledge_keyframe_sent(80, pending_idr.queue_id);
        assert!(
            pframes_dropped(&session.keyframe_recovery, 80),
            "IDR2 之后的 P3 已丢失，IDR2 发送完成也不能解除门禁"
        );
        session.video_queue.note_completed(80, pending_idr.queue_id);
        drop(pending_idr);

        // IDR4 是 FIFO 入队的正常关键帧，应在入队时立即解除此前门禁。
        assert_eq!(session.submit_video_frame_realtime(&rt, &frame(true)), 0);
        assert!(
            !pframes_dropped(&session.keyframe_recovery, 80),
            "已成功进入 FIFO 的新 IDR 必须原子解除旧门禁"
        );

        client_session.close();
        host_session.close();
    }

    #[test]
    fn old_keyframe_ack_cannot_clear_later_pframe_drop() {
        let recovery = Arc::new(std::sync::Mutex::new(KeyframeRecovery::default()));
        note_keyframe_requested(&recovery, 70, 10);
        mark_pframes_dropped(&recovery, 70, 11);

        acknowledge_keyframe_sent(&recovery, 70, 10);
        assert!(pframes_dropped(&recovery, 70));

        note_keyframe_requested(&recovery, 70, 12);
        acknowledge_keyframe_sent(&recovery, 70, 11);
        assert!(pframes_dropped(&recovery, 70));

        acknowledge_keyframe_sent(&recovery, 70, 12);
        assert!(!pframes_dropped(&recovery, 70));
    }

    #[test]
    fn gop_gate_holds_stale_idr_followers_until_latest_idr() {
        let mut gate = VideoGopGate::default();
        assert!(!gate.should_send(70, 10, true, Some(30)));
        assert!(!gate.should_send(70, 20, false, Some(30)));
        assert!(!gate.should_send(70, 25, true, Some(30)));
        assert!(gate.should_send(70, 30, true, Some(30)));
        assert!(gate.should_send(70, 31, false, Some(30)));
        gate.note_idr_sent(70, 30);
        assert!(!gate.should_send(70, 15, true, Some(30)));
        assert!(gate.should_send(70, 32, false, Some(30)));

        gate.wait_for_next_idr(70, 40);
        assert!(!gate.should_send(70, 41, false, Some(40)));
        assert!(gate.should_send(70, 45, true, Some(45)));
        assert!(gate.should_send(70, 46, false, Some(45)));
        assert!(gate.should_send(71, 47, false, None));
        assert!(gate.should_send(71, 48, true, None));
    }

    #[test]
    fn video_route_switches_only_with_idr_in_both_directions() {
        let mut routes = VideoRouteState::default();

        assert!(!routes.can_send_pframe(90, false));
        assert!(routes.needs_quic_stream_reset(90));

        routes.note_sent(90, VideoSendRoute::Quic);
        assert!(routes.can_send_pframe(90, false));
        assert!(!routes.should_try_webrtc(90, false, true));
        assert!(routes.should_try_webrtc(90, true, true));
        assert!(!routes.needs_quic_stream_reset(90));

        routes.note_sent(90, VideoSendRoute::WebRtc);
        assert!(routes.can_send_pframe(90, true));
        assert!(!routes.can_send_pframe(90, false));
        assert!(!routes.should_try_webrtc(90, false, false));
        assert!(routes.needs_quic_stream_reset(90));

        routes.note_sent(90, VideoSendRoute::Quic);
        assert!(routes.can_send_pframe(90, true));
        assert!(!routes.needs_quic_stream_reset(90));
    }

    #[tokio::test]
    async fn route_keyframe_retry_survives_full_control_queue() {
        let recovery = Arc::new(std::sync::Mutex::new(KeyframeRecovery::default()));
        mark_pframes_dropped(&recovery, 91, 1);
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(1);
        let filler = pb::ControlEnvelope {
            seq: 1,
            payload: None,
        };
        ctrl_tx.try_send(filler.clone()).unwrap();

        start_route_keyframe_retry(ctrl_tx.downgrade(), Arc::clone(&recovery), 91);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(ctrl_rx.try_recv().unwrap().seq, filler.seq);

        let retried = tokio::time::timeout(Duration::from_secs(1), ctrl_rx.recv())
            .await
            .expect("首次控制队列满后必须继续请求关键帧")
            .unwrap();
        assert!(matches!(
            retried.payload,
            Some(pb::control_envelope::Payload::RequestKeyframe(rk))
                if rk.window_id == 91
        ));
        recovery.lock().unwrap().dropped_pframes_after.remove(&91);
    }
}
