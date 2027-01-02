//! Dialing a host by its node id and carrying one mux stream over the connection.

use std::{
    net::SocketAddr,
    sync::Arc,
    time::{Duration, Instant},
};

use iroh::{
    Endpoint, EndpointAddr, EndpointId,
    endpoint::{Connection, ConnectionError, RecvStream, SendStream},
};
use n0_future::StreamExt;
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    net::UnixStream,
    sync::mpsc,
};

use crate::{
    control::{
        ControlClient, ControlError, LeaseConfig, LeaseEvent, LeaseWatcherHandle,
        spawn_lease_watcher,
    },
    endpoint::{self, ADMIN_ALPN, MUX_ALPN, Relay},
    serve::{ActiveSessionGuard, CLOSE_MUX_FAILED, CLOSE_NOT_AUTHORIZED, SharedEndpoint},
    state::StateDir,
    swarm::load_state_swarm,
};

/// Why a dial failed. The CLI maps `Denied` to exit code 2 and `Unreachable` to 3.
#[derive(Debug)]
pub enum DialError {
    /// The host or the relay refused this device.
    Denied(String),
    /// The host could not be reached, or the connection failed.
    Unreachable(String),
}

impl std::fmt::Display for DialError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Denied(msg) | Self::Unreachable(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for DialError {}

impl From<anyhow::Error> for DialError {
    fn from(err: anyhow::Error) -> Self {
        Self::Unreachable(format!("{err:#}"))
    }
}

/// An open mux stream to a host.
pub struct MuxStream {
    pub endpoint: Endpoint,
    pub conn: Connection,
    pub send: SendStream,
    pub recv: RecvStream,
    pub _lease: Option<LeaseWatcherHandle>,
    /// Fires with a human-readable reason when the local swarm lease watcher revokes or expires
    /// the connection.
    pub lease_revoked: Option<tokio::sync::watch::Receiver<Option<String>>>,
    _session: Option<ActiveSessionGuard>,
}

/// Connects to `host` via the pinned relay and direct IP paths (using remembered addresses and
/// `extra` hints) and opens the mux stream.
pub async fn connect(
    state: Arc<StateDir>,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
) -> Result<MuxStream, DialError> {
    connect_with_lease_config(state, host, extra, timeout, LeaseConfig::default()).await
}

const STALE_RETRY_DELAY: Duration = Duration::from_secs(4);
const REBIND_RETRY_DELAY: Duration = Duration::from_secs(4);

fn start_connect(
    endpoint: Endpoint,
    addr: EndpointAddr,
    alpn: &'static [u8],
) -> std::pin::Pin<
    Box<dyn Future<Output = Result<Connection, iroh::endpoint::ConnectError>> + Send>,
> {
    Box::pin(async move { endpoint.connect(addr, alpn).await })
}

enum DialEndpoint {
    BindFresh,
    Borrowed(Endpoint),
    Shared(SharedEndpoint),
}

impl DialEndpoint {
    fn shared(&self) -> Option<&SharedEndpoint> {
        match self {
            Self::Shared(shared) => Some(shared),
            Self::BindFresh | Self::Borrowed(_) => None,
        }
    }
}

/// Connects to `host` using an explicit `LeaseConfig` for swarm freshness enforcement.
pub async fn connect_with_lease_config(
    state: Arc<StateDir>,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
    lease: LeaseConfig,
) -> Result<MuxStream, DialError> {
    connect_with_endpoint(DialEndpoint::BindFresh, state, host, extra, timeout, lease, None, MUX_ALPN).await
}

/// Connects to `host` on an explicit ALPN (e.g. `ADMIN_ALPN`).
pub async fn connect_alpn(
    state: Arc<StateDir>,
    host: EndpointId,
    timeout: Duration,
    alpn: &'static [u8],
) -> Result<MuxStream, DialError> {
    connect_with_endpoint(DialEndpoint::BindFresh, state, host, &[], timeout, LeaseConfig::default(), None, alpn).await
}

/// Connects to `host` on an explicit ALPN reusing an existing `Endpoint` so concurrent
/// admin probes share one relay connection for this `EndpointId`.
pub async fn connect_alpn_on_endpoint(
    endpoint: Endpoint,
    state: Arc<StateDir>,
    host: EndpointId,
    timeout: Duration,
    alpn: &'static [u8],
) -> Result<MuxStream, DialError> {
    connect_with_endpoint(
        DialEndpoint::Borrowed(endpoint),
        state,
        host,
        &[],
        timeout,
        LeaseConfig::default(),
        None,
        alpn,
    )
    .await
}

/// Connects to `host` reusing an existing `Endpoint` (e.g. `cterm-net serve`'s endpoint) so
/// outbound dials never open a second relay connection with the same `EndpointId`.
pub async fn connect_on_endpoint(
    endpoint: Endpoint,
    state: Arc<StateDir>,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
    lease: LeaseConfig,
    path_tx: Option<mpsc::UnboundedSender<&'static str>>,
) -> Result<MuxStream, DialError> {
    connect_with_endpoint(DialEndpoint::Borrowed(endpoint), state, host, extra, timeout, lease, path_tx, MUX_ALPN).await
}

async fn connect_with_endpoint(
    dial_endpoint: DialEndpoint,
    state: Arc<StateDir>,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
    lease: LeaseConfig,
    path_tx: Option<mpsc::UnboundedSender<&'static str>>,
    alpn: &'static [u8],
) -> Result<MuxStream, DialError> {
    let deadline = Instant::now() + timeout;
    let remaining = |cap: Duration| -> Duration {
        deadline
            .saturating_duration_since(Instant::now())
            .min(cap)
            .max(Duration::from_millis(1))
    };

    let local = check_local_dial_allowed(&state, host)?;
    let client = ControlClient::from_swarm(&state, &local)
        .map_err(|err| DialError::Unreachable(format!("relay control init: {err:#}")))?;
    let relay = state
        .relay()?
        .ok_or_else(|| DialError::Unreachable("no relay configured".into()))?;
    let (mut endpoint, mut endpoint_gen) = match &dial_endpoint {
        DialEndpoint::BindFresh => (endpoint::bind(&state, &[], Relay::Configured).await?, 0),
        DialEndpoint::Borrowed(ep) => (ep.clone(), 0),
        DialEndpoint::Shared(shared) => shared.current_ready(remaining(Duration::from_secs(4))).await,
    };
    let mut addr = EndpointAddr::new(host).with_relay_url(relay);
    let mut seen_addrs = Vec::new();
    if let Some(remembered) = state.addresses()?.get(&host) {
        for &a in remembered {
            if !seen_addrs.contains(&a) {
                seen_addrs.push(a);
                addr = addr.with_ip_addr(a);
            }
        }
    }
    for &extra in extra {
        if !seen_addrs.contains(&extra) {
            seen_addrs.push(extra);
            addr = addr.with_ip_addr(extra);
        }
    }
    if deadline.saturating_duration_since(Instant::now()).is_zero() {
        return Err(DialError::Unreachable(format!("{host}: no answer within {timeout:?}")));
    }

    // Run relay freshness verification concurrently with the QUIC handshake so high-RTT links
    // don't pay serial TCP+TLS control round trips before dialing, while still failing closed
    // before `open_bi()` (and immediately aborting dials to kicked/offline peers).
    let (conn, sent_at, session_guard) = {
        let freshness_budget = remaining(Duration::from_secs(10));
        let mut freshness_fut = Some(Box::pin(client.freshness_check(&state, Some(host), freshness_budget)));
        let mut connect_fut = Some(start_connect(endpoint.clone(), addr.clone(), alpn));
        let mut verified_sent_at: Option<Instant> = None;
        let mut connected: Option<Result<(Connection, Option<ActiveSessionGuard>), DialError>> = None;
        let mut nudged = false;
        let mut rebound = false;
        let mut stale_nudge_at: Option<tokio::time::Instant> = None;
        let mut rebind_at: Option<tokio::time::Instant> = None;
        let deadline_at = tokio::time::Instant::from_std(deadline);

        loop {
        if let (Some(sent_at), Some(Ok(_))) = (verified_sent_at, connected.as_ref()) {
            let (conn, guard) = connected.take().expect("checked").expect("checked");
            break (conn, sent_at, guard);
        }
        tokio::select! {
            res = async { freshness_fut.as_mut().expect("checked").await }, if freshness_fut.is_some() => {
                freshness_fut = None;
                match res {
                    Ok((_verified, sent_at)) => {
                        verified_sent_at = Some(sent_at);
                        if let Some(conn_result) = connected.take() {
                            match conn_result {
                                Ok((conn, guard)) => break (conn, sent_at, guard),
                                Err(err) => {
                                    let left = deadline.saturating_duration_since(Instant::now());
                                    if !nudged && left > Duration::from_secs(2) {
                                        nudged = true;
                                        let refreshed = refresh_or_nudge(
                                            &dial_endpoint,
                                            &mut endpoint,
                                            &mut endpoint_gen,
                                            remaining(Duration::from_secs(2)),
                                        )
                                        .await;
                                        if refreshed {
                                            rebound = true;
                                        }
                                        connect_fut = Some(start_connect(endpoint.clone(), addr.clone(), alpn));
                                        if dial_endpoint.shared().is_some() && !rebound {
                                            rebind_at = Some(tokio::time::Instant::now() + REBIND_RETRY_DELAY);
                                        }
                                    } else {
                                        return Err(err);
                                    }
                                }
                            }
                        } else if !nudged {
                            // Freshness succeeded (relay IP is reachable on the current network);
                            // if the initial QUIC handshake stalls (stale relay socket, NAT mapping,
                            // or early packet loss), refresh the endpoint and restart `connect`
                            // instead of waiting out the full dial timeout.
                            stale_nudge_at = Some(tokio::time::Instant::now() + STALE_RETRY_DELAY);
                        }
                    }
                    Err(err) => {
                        if let Some(Ok((conn, _guard))) = connected.take() {
                            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm freshness check denied");
                        }
                        return Err(map_freshness_error(err));
                    }
                }
            }
            res = async { connect_fut.as_mut().expect("checked").await }, if connect_fut.is_some() => {
                connect_fut = None;
                stale_nudge_at = None;
                rebind_at = None;
                match res {
                    Ok(conn) => {
                        // Reserve an active-session slot before `open_bi()` so a concurrent
                        // `StalledDial` rebind cannot close the endpoint underneath us.
                        let guard = dial_endpoint.shared().map(|s| s.enter_session());
                        if let Some(sent_at) = verified_sent_at {
                            break (conn, sent_at, guard);
                        }
                        connected = Some(Ok((conn, guard)));
                    }
                    Err(err) => {
                        if let Some(denied) = relay_denial(&endpoint) {
                            return Err(denied);
                        }
                        let dial_err = DialError::Unreachable(format!("{host}: {err}"));
                        if verified_sent_at.is_some() {
                            let left = deadline.saturating_duration_since(Instant::now());
                            if !nudged && left > Duration::from_secs(2) {
                                nudged = true;
                                let refreshed = refresh_or_nudge(
                                    &dial_endpoint,
                                    &mut endpoint,
                                    &mut endpoint_gen,
                                    remaining(Duration::from_secs(2)),
                                )
                                .await;
                                if refreshed {
                                    rebound = true;
                                }
                                connect_fut = Some(start_connect(endpoint.clone(), addr.clone(), alpn));
                                if dial_endpoint.shared().is_some() && !rebound {
                                    rebind_at = Some(tokio::time::Instant::now() + REBIND_RETRY_DELAY);
                                }
                            } else if !rebound
                                && let Some(shared) = dial_endpoint.shared()
                                && !shared.has_active_sessions()
                                && left > Duration::from_secs(3)
                            {
                                rebound = true;
                                (endpoint, endpoint_gen) = shared
                                    .request_idle_rebind(remaining(Duration::from_secs(4)))
                                    .await;
                                connect_fut = Some(start_connect(endpoint.clone(), addr.clone(), alpn));
                            } else {
                                return Err(dial_err);
                            }
                        } else {
                            // Let in-flight freshness check finish so a kicked peer still returns Denied.
                            connected = Some(Err(dial_err));
                        }
                    }
                }
            }
            _ = async { tokio::time::sleep_until(stale_nudge_at.expect("checked")).await }, if stale_nudge_at.is_some() => {
                stale_nudge_at = None;
                let left = deadline.saturating_duration_since(Instant::now());
                if !nudged && connect_fut.is_some() && left > Duration::from_secs(2) {
                    nudged = true;
                    // Cancel the stalled handshake so QUIC restarts with fresh PTO timers after
                    // refreshing network/relay paths.
                    drop(connect_fut.take());
                    let refreshed = refresh_or_nudge(
                        &dial_endpoint,
                        &mut endpoint,
                        &mut endpoint_gen,
                        remaining(Duration::from_secs(2)),
                    )
                    .await;
                    if refreshed {
                        rebound = true;
                    }
                    connect_fut = Some(start_connect(endpoint.clone(), addr.clone(), alpn));
                    if dial_endpoint.shared().is_some() && !rebound {
                        rebind_at = Some(tokio::time::Instant::now() + REBIND_RETRY_DELAY);
                    }
                }
            }
            _ = async { tokio::time::sleep_until(rebind_at.expect("checked")).await }, if rebind_at.is_some() => {
                rebind_at = None;
                let left = deadline.saturating_duration_since(Instant::now());
                if !rebound
                    && connect_fut.is_some()
                    && let Some(shared) = dial_endpoint.shared()
                    && !shared.has_active_sessions()
                    && left > Duration::from_secs(3)
                {
                    rebound = true;
                    drop(connect_fut.take());
                    (endpoint, endpoint_gen) = shared
                        .request_idle_rebind(remaining(Duration::from_secs(4)))
                        .await;
                    connect_fut = Some(start_connect(endpoint.clone(), addr.clone(), alpn));
                }
            }
            _ = tokio::time::sleep_until(deadline_at) => {
                if let Some(Ok((conn, _guard))) = connected.take() {
                    conn.close(0u32.into(), b"dial timed out");
                }
                if !nudged && !matches!(dial_endpoint, DialEndpoint::BindFresh) {
                    let ep = endpoint.clone();
                    tokio::spawn(async move {
                        ep.network_change().await;
                    });
                }
                return Err(relay_denial(&endpoint).unwrap_or_else(|| {
                    DialError::Unreachable(format!("{host}: no answer within {timeout:?}"))
                }));
            }
        }
        }
    };
    if Instant::now() >= sent_at + lease.ttl {
        conn.close(CLOSE_NOT_AUTHORIZED.into(), b"freshness lease expired");
        return Err(DialError::Denied("freshness lease expired before opening mux stream".into()));
    }
    let (revoke_tx, revoke_rx) = tokio::sync::watch::channel::<Option<String>>(None);
    let conn_for_watcher = conn.clone();
    let lease_handle = Some(spawn_lease_watcher(
        state.clone(),
        lease,
        Some(sent_at),
        Some(host),
        move |ev| {
            if let LeaseEvent::Revoked(reason) = ev {
                let msg = match reason {
                    crate::control::RevokeReason::SelfRevoked => {
                        "this device was revoked from the swarm".to_string()
                    }
                    crate::control::RevokeReason::PeerRevoked(id) => {
                        format!("host {id} was removed from the swarm")
                    }
                    crate::control::RevokeReason::LeaseExpired(detail) => {
                        format!("swarm freshness lease expired: {detail}")
                    }
                };
                let _ = revoke_tx.send(Some(msg));
                conn_for_watcher.close(
                    CLOSE_NOT_AUTHORIZED.into(),
                    b"swarm revoked or lease expired",
                );
            }
        },
    ));
    let lease_revoked = Some(revoke_rx);

    let open_budget = remaining(Duration::from_secs(10));
    let (send, recv) = tokio::time::timeout(open_budget, conn.open_bi())
        .await
        .map_err(|_| DialError::Unreachable(format!("{host}: opening mux stream timed out")))?
        .map_err(|err| closed_error(&conn).unwrap_or(DialError::Unreachable(err.to_string())))?;
    watch_path(state, conn.clone(), path_tx);
    Ok(MuxStream {
        endpoint,
        conn,
        send,
        recv,
        _lease: lease_handle,
        lease_revoked,
        _session: session_guard,
    })
}

/// Refreshes a shared endpoint (waiting out an in-progress rebind if any) or nudges `network_change()`
/// on the current endpoint. Returns `true` if `serve` already swapped to a newer endpoint generation.
async fn refresh_or_nudge(
    dial_endpoint: &DialEndpoint,
    endpoint: &mut Endpoint,
    endpoint_gen: &mut u64,
    budget: Duration,
) -> bool {
    if let Some(shared) = dial_endpoint.shared() {
        let (latest, latest_gen) = shared.current_ready(budget).await;
        if latest_gen != *endpoint_gen {
            *endpoint = latest;
            *endpoint_gen = latest_gen;
            return true;
        }
    }
    let _ = tokio::time::timeout(budget, endpoint.network_change()).await;
    if let Some(shared) = dial_endpoint.shared() {
        let (latest, latest_gen) = shared.current();
        if latest_gen != *endpoint_gen {
            *endpoint = latest;
            *endpoint_gen = latest_gen;
            return true;
        }
    }
    false
}

fn map_freshness_error(err: ControlError) -> DialError {
    match err {
        ControlError::Revoked(msg) => DialError::Denied(format!("revoked: {msg}")),
        ControlError::PeerRevoked(id) => {
            DialError::Denied(format!("host {id} is not an active swarm member"))
        }
        ControlError::Conflict { .. }
        | ControlError::OfferGone
        | ControlError::Transport(_) => {
            DialError::Unreachable(format!("relay freshness check failed: {err}"))
        }
    }
}

/// The refusal behind a connection the host closed, if it was one.
pub fn closed_error(conn: &Connection) -> Option<DialError> {
    match conn.close_reason()? {
        ConnectionError::ApplicationClosed(close) => {
            let reason = String::from_utf8_lossy(&close.reason).into_owned();
            let code = close.error_code.into_inner();
            if code == u64::from(CLOSE_NOT_AUTHORIZED) {
                Some(DialError::Denied(format!("host refused this device: {reason}")))
            } else if code == u64::from(CLOSE_MUX_FAILED) {
                Some(DialError::Unreachable(format!("host error: {reason}")))
            } else {
                None
            }
        }
        _ => None,
    }
}

fn relay_denial(endpoint: &Endpoint) -> Option<DialError> {
    use iroh::Watcher;
    endpoint.home_relay_status().get().into_iter().find_map(|status| {
        status
            .auth_denied_reason()
            .map(|reason| DialError::Denied(format!("relay refused this device: {reason}")))
    })
}

/// Prefix of the stderr line reporting the path the connection uses: `direct` or `relay`. The app
/// reads it to show how a window is connected; it is not an error message.
pub const PATH_REPORT_PREFIX: &str = "cterm-net: path ";

/// Reports each change of the selected path on stderr (or `path_tx`), and records the direct
/// address the connection settles on, so the next dial tries it first.
fn watch_path(
    state: Arc<StateDir>,
    conn: Connection,
    path_tx: Option<mpsc::UnboundedSender<&'static str>>,
) {
    tokio::spawn(async move {
        let host = conn.remote_id();
        let mut last = None;
        let mut last_kind = None;
        let mut paths = conn.paths_stream();
        while let Some(list) = paths.next().await {
            let Some(path) = list.iter().find(|p| p.is_selected()) else { continue };
            let kind = if path.is_ip() { "direct" } else { "relay" };
            if last_kind != Some(kind) {
                last_kind = Some(kind);
                if let Some(tx) = &path_tx {
                    let _ = tx.send(kind);
                } else {
                    eprintln!("{PATH_REPORT_PREFIX}{kind}");
                }
            }
            let selected = match path.remote_addr() {
                iroh::TransportAddr::Ip(addr) => Some(*addr),
                _ => None,
            };
            if let Some(addr) = selected
                && last != Some(addr)
            {
                last = Some(addr);
                if let Err(err) = state.remember_address(&host, addr) {
                    eprintln!("cterm-net: remembering {addr}: {err:#}");
                }
            }
        }
    });
}

// Local dial proxy protocol between `cterm-net dial` and a running `cterm-net serve`.
// Sharing `serve`'s single iroh `Endpoint` prevents outbound dials from opening a second relay
// connection with the same `EndpointId` (which causes `iroh-relay` to deactivate `serve`).

const PROXY_TAG_READY: u8 = 0x00;
const PROXY_TAG_DATA: u8 = 0x01;
const PROXY_TAG_PATH: u8 = 0x02;
const PROXY_TAG_ERR_DENIED: u8 = 0x03;
const PROXY_TAG_ERR_UNREACHABLE: u8 = 0x04;
const PROXY_TAG_EOF: u8 = 0x05;
const MAX_PROXY_FRAME_LEN: usize = 4 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
struct ProxyDialRequest {
    host: String,
    addrs: Vec<SocketAddr>,
    timeout_ms: u64,
    #[serde(default)]
    alpn: Option<String>,
}

async fn write_proxy_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    tag: u8,
    payload: &[u8],
) -> std::io::Result<()> {
    let mut header = [0u8; 5];
    header[0] = tag;
    header[1..5].copy_from_slice(&(payload.len() as u32).to_be_bytes());
    writer.write_all(&header).await?;
    if !payload.is_empty() {
        writer.write_all(payload).await?;
    }
    writer.flush().await
}

async fn read_proxy_frame<R: AsyncRead + Unpin>(reader: &mut R) -> std::io::Result<Option<(u8, Vec<u8>)>> {
    let mut header = [0u8; 5];
    match reader.read_exact(&mut header).await {
        Ok(_) => {}
        Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(err) => return Err(err),
    }
    let tag = header[0];
    let len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize;
    if len > MAX_PROXY_FRAME_LEN {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("dial proxy frame too large ({len} bytes)"),
        ));
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        reader.read_exact(&mut payload).await?;
    }
    Ok(Some((tag, payload)))
}

/// Handles one local `cterm-net dial` client connected to `serve.sock` using `serve`'s endpoint.
pub(crate) async fn serve_dial_proxy_stream(
    shared: SharedEndpoint,
    state: Arc<StateDir>,
    lease: LeaseConfig,
    stream: UnixStream,
) {
    let (read_half, mut write_half) = stream.into_split();
    let mut reader = BufReader::new(read_half);
    let mut line = String::new();
    match tokio::time::timeout(Duration::from_secs(5), reader.read_line(&mut line)).await {
        Ok(Ok(n)) if n > 0 && n <= 65536 => {}
        _ => {
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_UNREACHABLE, b"invalid dial request").await;
            return;
        }
    }
    let req: ProxyDialRequest = match serde_json::from_str(line.trim_end()) {
        Ok(req) => req,
        Err(err) => {
            let msg = format!("invalid dial request: {err}");
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_UNREACHABLE, msg.as_bytes()).await;
            return;
        }
    };
    let host: EndpointId = match req.host.parse() {
        Ok(id) => id,
        Err(err) => {
            let msg = format!("invalid host id: {err}");
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_UNREACHABLE, msg.as_bytes()).await;
            return;
        }
    };
    let timeout = Duration::from_millis(req.timeout_ms.clamp(100, 120_000));
    let (path_tx, mut path_rx) = mpsc::unbounded_channel::<&'static str>();

    let alpn: &'static [u8] = match req.alpn.as_deref() {
        None | Some("cterm/mux/1") => MUX_ALPN,
        Some("cterm/admin/1") => ADMIN_ALPN,
        Some(other) => {
            let msg = format!("unsupported ALPN: {other}");
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_UNREACHABLE, msg.as_bytes()).await;
            return;
        }
    };
    let connect_fut = connect_with_endpoint(
        DialEndpoint::Shared(shared.clone()),
        state,
        host,
        &req.addrs,
        timeout,
        lease,
        Some(path_tx),
        alpn,
    );
    tokio::pin!(connect_fut);
    let mut watch_client_eof = true;
    let mux_stream = loop {
        tokio::select! {
            res = &mut connect_fut => match res {
                Ok(s) => break s,
                Err(DialError::Denied(msg)) => {
                    let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_DENIED, msg.as_bytes()).await;
                    return;
                }
                Err(DialError::Unreachable(msg)) => {
                    let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_UNREACHABLE, msg.as_bytes()).await;
                    return;
                }
            },
            eof = reader.fill_buf(), if watch_client_eof => match eof {
                Ok([]) | Err(_) => return,
                Ok(_) => watch_client_eof = false,
            }
        }
    };

    if write_proxy_frame(&mut write_half, PROXY_TAG_READY, &[]).await.is_err() {
        mux_stream.conn.close(0u32.into(), b"");
        return;
    }

    let MuxStream {
        endpoint: _shared,
        conn,
        mut send,
        mut recv,
        _lease,
        lease_revoked,
        _session,
    } = mux_stream;

    // Upload: raw bytes from local client -> remote QUIC send stream.
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut reader, &mut send).await;
        let _ = send.finish();
    });

    // Download + path notifications -> framed local Unix socket writes.
    let mut buf = vec![0u8; 65536];
    let mut down_err: Option<DialError> = None;
    loop {
        tokio::select! {
            biased;
            Some(kind) = path_rx.recv() => {
                if write_proxy_frame(&mut write_half, PROXY_TAG_PATH, kind.as_bytes()).await.is_err() {
                    break;
                }
            }
            res = recv.read(&mut buf) => {
                match res {
                    Ok(Some(n)) => {
                        if write_proxy_frame(&mut write_half, PROXY_TAG_DATA, &buf[..n]).await.is_err() {
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(err) => {
                        down_err = Some(closed_error(&conn).unwrap_or_else(|| {
                            DialError::Unreachable(format!("connection lost: {err}"))
                        }));
                        break;
                    }
                }
            }
        }
    }

    up.abort();
    let refused = closed_error(&conn).or_else(|| {
        lease_revoked
            .as_ref()
            .and_then(|rx| rx.borrow().clone())
            .map(DialError::Denied)
    });
    // Close only this peer connection — NEVER close the shared serve endpoint.
    conn.close(0u32.into(), b"");
    drop(_lease);

    match refused.or(down_err) {
        Some(DialError::Denied(msg)) => {
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_DENIED, msg.as_bytes()).await;
        }
        Some(DialError::Unreachable(msg)) => {
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_ERR_UNREACHABLE, msg.as_bytes()).await;
        }
        None => {
            let _ = write_proxy_frame(&mut write_half, PROXY_TAG_EOF, &[]).await;
        }
    }
}

fn check_local_dial_allowed(
    state: &StateDir,
    host: EndpointId,
) -> Result<crate::swarm::VerifiedSwarm, DialError> {
    let local = load_state_swarm(state)
        .map_err(|err| DialError::Denied(format!("swarm state unavailable: {err:#}")))?
        .ok_or_else(|| DialError::Denied("this machine is not enrolled in a swarm".into()))?;
    let self_id = state
        .node_key()
        .map_err(|err| DialError::Denied(format!("node key unavailable: {err:#}")))?
        .public();
    if !local.is_member(&self_id) {
        return Err(DialError::Denied("this device was removed from the swarm".into()));
    }
    if !local.is_admin(&self_id) {
        return Err(DialError::Denied(
            "only admin devices can initiate mesh connections".into(),
        ));
    }
    if !local.is_member(&host) {
        return Err(DialError::Denied(format!("host {host} is not an active swarm member")));
    }
    if host == self_id {
        return Err(DialError::Unreachable("cannot dial this machine's own node id".into()));
    }
    Ok(local)
}

/// Attempts to dial `host` through a locally running `cterm-net serve` daemon's Unix socket.
/// Returns `None` if `serve` is not running (so caller can fall back to binding its own endpoint).
pub async fn dial_stdio_via_proxy(
    state: &StateDir,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
) -> Option<Result<(), DialError>> {
    if let Err(err) = check_local_dial_allowed(state, host) {
        return Some(Err(err));
    }
    let sock_path = state.dial_proxy_socket_path();
    let stream = match tokio::time::timeout(Duration::from_secs(1), UnixStream::connect(&sock_path)).await {
        Ok(Ok(stream)) => stream,
        _ => return None,
    };

    let (mut read_half, mut write_half) = stream.into_split();
    let req = ProxyDialRequest {
        host: host.to_string(),
        addrs: extra.to_vec(),
        timeout_ms: timeout.as_millis() as u64,
        alpn: None,
    };
    let mut req_line = match serde_json::to_string(&req) {
        Ok(s) => s,
        Err(err) => return Some(Err(DialError::Unreachable(format!("encoding dial request: {err}")))),
    };
    req_line.push('\n');
    if write_half.write_all(req_line.as_bytes()).await.is_err() || write_half.flush().await.is_err() {
        return None;
    }

    // Wait for TAG_READY (or early error) before reading stdin.
    loop {
        match read_proxy_frame(&mut read_half).await {
            Ok(Some((PROXY_TAG_READY, _))) => break,
            Ok(Some((PROXY_TAG_PATH, payload))) => {
                if let Ok(kind) = std::str::from_utf8(&payload) {
                    eprintln!("{PATH_REPORT_PREFIX}{kind}");
                }
            }
            Ok(Some((PROXY_TAG_ERR_DENIED, payload))) => {
                return Some(Err(DialError::Denied(
                    String::from_utf8_lossy(&payload).into_owned(),
                )));
            }
            Ok(Some((PROXY_TAG_ERR_UNREACHABLE, payload))) => {
                return Some(Err(DialError::Unreachable(
                    String::from_utf8_lossy(&payload).into_owned(),
                )));
            }
            Ok(Some((PROXY_TAG_EOF, _))) => return Some(Ok(())),
            Ok(None) | Err(_) => return None,
            Ok(Some(_)) => {}
        }
    }

    let up = tokio::spawn(async move {
        let mut stdin = tokio::io::stdin();
        let _ = tokio::io::copy(&mut stdin, &mut write_half).await;
        let _ = write_half.shutdown().await;
    });

    let mut stdout = tokio::io::stdout();
    let outcome = loop {
        match read_proxy_frame(&mut read_half).await {
            Ok(Some((PROXY_TAG_DATA, payload))) => {
                if let Err(err) = stdout.write_all(&payload).await {
                    break Err(DialError::Unreachable(format!("stdout write failed: {err}")));
                }
                let _ = stdout.flush().await;
            }
            Ok(Some((PROXY_TAG_PATH, payload))) => {
                if let Ok(kind) = std::str::from_utf8(&payload) {
                    eprintln!("{PATH_REPORT_PREFIX}{kind}");
                }
            }
            Ok(Some((PROXY_TAG_ERR_DENIED, payload))) => {
                break Err(DialError::Denied(
                    String::from_utf8_lossy(&payload).into_owned(),
                ));
            }
            Ok(Some((PROXY_TAG_ERR_UNREACHABLE, payload))) => {
                break Err(DialError::Unreachable(
                    String::from_utf8_lossy(&payload).into_owned(),
                ));
            }
            Ok(Some((PROXY_TAG_EOF, _))) | Ok(None) => break Ok(()),
            Err(err) => break Err(DialError::Unreachable(format!("dial proxy lost: {err}"))),
            Ok(Some(_)) => {}
        }
    };

    up.abort();
    Some(outcome)
}

/// Returns `true` when a local `cterm-net serve` reporting `serve_ready` understands
/// `ProxyDialRequest.alpn` (every monotonic `cterm-net <major>.<build>` with `major >= 1`,
/// or an exact match with `current_version`).
pub(crate) fn proxy_supports_alpn(serve_ready: &str, current_version: &str) -> bool {
    let ready = serve_ready.trim();
    if ready.is_empty() {
        return false;
    }
    if ready == current_version.trim() {
        return true;
    }
    let Some(rest) = ready.strip_prefix("cterm-net ") else {
        return false;
    };
    let mut parts = rest.split('.');
    let (Some(major), Some(build), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    if major.is_empty()
        || build.is_empty()
        || !major.bytes().all(|b| b.is_ascii_digit())
        || !build.bytes().all(|b| b.is_ascii_digit())
    {
        return false;
    }
    major.parse::<u64>().ok().is_some_and(|m| m >= 1)
}

/// Runs a single request/response exchange on `alpn` through the local `cterm-net serve`
/// dial proxy when it is running a build that understands `alpn`.
/// Returns `None` when the local proxy is unavailable or older, so the caller can bind its
/// own endpoint.
pub(crate) async fn exchange_via_proxy(
    state: &StateDir,
    host: EndpointId,
    alpn: &'static [u8],
    timeout: Duration,
    request_header: &[u8],
    payload_file: Option<&std::path::Path>,
) -> Option<Result<Vec<u8>, DialError>> {
    if let Err(err) = check_local_dial_allowed(state, host) {
        return Some(Err(err));
    }
    let ready = std::fs::read_to_string(state.path("serve-ready")).ok()?;
    if !proxy_supports_alpn(&ready, &crate::build_version()) {
        return None;
    }
    let sock_path = state.dial_proxy_socket_path();
    let stream = match tokio::time::timeout(Duration::from_secs(1), UnixStream::connect(&sock_path)).await {
        Ok(Ok(stream)) => stream,
        _ => return None,
    };

    let (mut read_half, mut write_half) = stream.into_split();
    let alpn_str = std::str::from_utf8(alpn).ok()?.to_string();
    let req = ProxyDialRequest {
        host: host.to_string(),
        addrs: Vec::new(),
        timeout_ms: timeout.as_millis() as u64,
        alpn: Some(alpn_str),
    };
    let mut req_line = match serde_json::to_string(&req) {
        Ok(s) => s,
        Err(err) => return Some(Err(DialError::Unreachable(format!("encoding dial request: {err}")))),
    };
    req_line.push('\n');
    if write_half.write_all(req_line.as_bytes()).await.is_err() || write_half.flush().await.is_err() {
        return None;
    }

    // Wait for PROXY_TAG_READY or early error.
    loop {
        match read_proxy_frame(&mut read_half).await {
            Ok(Some((PROXY_TAG_READY, _))) => break,
            Ok(Some((PROXY_TAG_PATH, _))) => {}
            Ok(Some((PROXY_TAG_ERR_DENIED, payload))) => {
                return Some(Err(DialError::Denied(
                    String::from_utf8_lossy(&payload).into_owned(),
                )));
            }
            Ok(Some((PROXY_TAG_ERR_UNREACHABLE, payload))) => {
                return Some(Err(DialError::Unreachable(
                    String::from_utf8_lossy(&payload).into_owned(),
                )));
            }
            Ok(Some((PROXY_TAG_EOF, _))) | Ok(None) => {
                return Some(Err(DialError::Unreachable(
                    "local dial proxy closed before connecting".into(),
                )));
            }
            Err(err) => {
                return Some(Err(DialError::Unreachable(format!("local dial proxy error: {err}"))));
            }
            Ok(Some(_)) => {}
        }
    }

    if let Err(err) = write_half.write_all(request_header).await {
        return Some(Err(DialError::Unreachable(format!("writing admin request: {err}"))));
    }
    if let Some(path) = payload_file {
        let mut file = match tokio::fs::File::open(path).await {
            Ok(f) => f,
            Err(err) => {
                return Some(Err(DialError::Unreachable(format!(
                    "opening {}: {err}",
                    path.display()
                ))));
            }
        };
        if let Err(err) = tokio::io::copy(&mut file, &mut write_half).await {
            return Some(Err(DialError::Unreachable(format!("streaming binary payload: {err}"))));
        }
    }
    if let Err(err) = write_half.shutdown().await {
        return Some(Err(DialError::Unreachable(format!("finishing admin request: {err}"))));
    }

    let mut response = Vec::new();
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        let frame = match tokio::time::timeout_at(deadline, read_proxy_frame(&mut read_half)).await {
            Ok(res) => res,
            Err(_) => {
                return Some(Err(DialError::Unreachable(
                    "timed out waiting for admin response".into(),
                )));
            }
        };
        match frame {
            Ok(Some((PROXY_TAG_DATA, payload))) => {
                if response.len() + payload.len() > 1024 * 1024 {
                    return Some(Err(DialError::Unreachable("admin response too large".into())));
                }
                response.extend_from_slice(&payload);
            }
            Ok(Some((PROXY_TAG_PATH, _))) => {}
            Ok(Some((PROXY_TAG_ERR_DENIED, payload))) => {
                return Some(Err(DialError::Denied(
                    String::from_utf8_lossy(&payload).into_owned(),
                )));
            }
            Ok(Some((PROXY_TAG_ERR_UNREACHABLE, payload))) => {
                return Some(Err(DialError::Unreachable(
                    String::from_utf8_lossy(&payload).into_owned(),
                )));
            }
            Ok(Some((PROXY_TAG_EOF, _))) | Ok(None) => return Some(Ok(response)),
            Err(err) => {
                return Some(Err(DialError::Unreachable(format!("dial proxy lost: {err}"))));
            }
            Ok(Some(_)) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proxy_supports_alpn_accepts_older_monotonic_serve_builds() {
        assert!(proxy_supports_alpn("cterm-net 1.1\n", "cterm-net 1.3"));
        assert!(proxy_supports_alpn("cterm-net 1.3", "cterm-net 1.3"));
        assert!(proxy_supports_alpn("cterm-net 2.0", "cterm-net 1.3"));
        assert!(!proxy_supports_alpn("cterm-net 0.1.0 89ba97c9eda8", "cterm-net 1.3"));
        assert!(proxy_supports_alpn(
            "cterm-net 0.1.0 89ba97c9eda8",
            "cterm-net 0.1.0 89ba97c9eda8"
        ));
        assert!(!proxy_supports_alpn("", "cterm-net 1.3"));
        assert!(!proxy_supports_alpn("cterm-net 0.1", "cterm-net 1.3"));
    }
}
