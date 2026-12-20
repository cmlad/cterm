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

use crate::{
    control::{
        ControlClient, ControlError, LeaseConfig, LeaseEvent, LeaseWatcherHandle,
        spawn_lease_watcher,
    },
    endpoint::{self, MUX_ALPN, Relay},
    serve::{CLOSE_MUX_FAILED, CLOSE_NOT_AUTHORIZED},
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
}

/// Connects to `host` (trying its remembered direct address, `extra` addresses, mDNS and the
/// relay together) and opens the mux stream.
pub async fn connect(
    state: Arc<StateDir>,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
) -> Result<MuxStream, DialError> {
    connect_with_lease_config(state, host, extra, timeout, LeaseConfig::default()).await
}

/// Connects to `host` using an explicit `LeaseConfig` for swarm freshness enforcement.
pub async fn connect_with_lease_config(
    state: Arc<StateDir>,
    host: EndpointId,
    extra: &[SocketAddr],
    timeout: Duration,
    lease: LeaseConfig,
) -> Result<MuxStream, DialError> {
    let swarm_enabled = state
        .is_swarm_enabled()
        .map_err(|err| DialError::Denied(format!("swarm state unavailable: {err:#}")))?;

    // Fast pre-dial local check so an already-known kick fails immediately without dialing.
    let control_client = if swarm_enabled {
        let local = load_state_swarm(&state)
            .map_err(|err| DialError::Denied(format!("swarm.log unavailable: {err:#}")))?
            .ok_or_else(|| DialError::Denied("swarm mode enabled without swarm.log".into()))?;
        let self_id = state
            .node_key()
            .map_err(|err| DialError::Denied(format!("node key unavailable: {err:#}")))?
            .public();
        if !local.is_member(&self_id) {
            return Err(DialError::Denied("this device was removed from the swarm".into()));
        }
        if !local.is_member(&host) {
            return Err(DialError::Denied(format!("host {host} is not an active swarm member")));
        }
        let client = ControlClient::from_swarm(&state, &local)
            .map_err(|err| DialError::Unreachable(format!("relay control init: {err:#}")))?;
        // Verify with relay before dialing so offline/kicked peers fail closed with Denied immediately.
        let _ = client
            .freshness_check(&state, Some(host), timeout.min(Duration::from_secs(10)))
            .await
            .map_err(|err| match err {
                ControlError::Revoked(msg) => DialError::Denied(format!("revoked: {msg}")),
                ControlError::PeerRevoked(id) => {
                    DialError::Denied(format!("host {id} is not an active swarm member"))
                }
                ControlError::Conflict { .. } | ControlError::Transport(_) => {
                    DialError::Unreachable(format!("relay freshness check failed: {err}"))
                }
            })?;
        Some(client)
    } else {
        None
    };

    let endpoint = endpoint::bind(&state, &[], Relay::Configured).await?;
    let mut addr = EndpointAddr::new(host);
    if let Some(relay) = state.relay()? {
        addr = addr.with_relay_url(relay);
    }
    if let Some(remembered) = state.addresses()?.get(&host) {
        addr = addr.with_ip_addr(*remembered);
    }
    for extra in extra {
        addr = addr.with_ip_addr(*extra);
    }
    let conn = match tokio::time::timeout(timeout, endpoint.connect(addr, MUX_ALPN)).await {
        Ok(Ok(conn)) => conn,
        Ok(Err(err)) => {
            return Err(relay_denial(&endpoint)
                .unwrap_or(DialError::Unreachable(format!("{host}: {err}"))));
        }
        Err(_) => {
            return Err(relay_denial(&endpoint).unwrap_or_else(|| {
                DialError::Unreachable(format!("{host}: no answer within {timeout:?}"))
            }));
        }
    };

    // Relay-ordered outbound admission AFTER QUIC handshake and immediately BEFORE open_bi(),
    // so a kick that committed during the handshake denies before any application stream opens.
    let lease_handle = if let Some(client) = control_client {
        let (_verified, sent_at) = match client
            .freshness_check(&state, Some(host), timeout.min(Duration::from_secs(10)))
            .await
        {
            Ok(res) => res,
            Err(err) => {
                conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm freshness check denied");
                return Err(match err {
                    ControlError::Revoked(msg) => DialError::Denied(format!("revoked: {msg}")),
                    ControlError::PeerRevoked(id) => {
                        DialError::Denied(format!("host {id} is not an active swarm member"))
                    }
                    ControlError::Conflict { .. } | ControlError::Transport(_) => {
                        DialError::Unreachable(format!("relay freshness check failed: {err}"))
                    }
                });
            }
        };
        if Instant::now() >= sent_at + lease.ttl {
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"freshness lease expired");
            return Err(DialError::Denied("freshness lease expired before opening mux stream".into()));
        }
        let conn_for_watcher = conn.clone();
        Some(spawn_lease_watcher(
            state.clone(),
            lease,
            Some(sent_at),
            Some(host),
            move |ev| {
                if let LeaseEvent::Revoked(_) = ev {
                    conn_for_watcher.close(
                        CLOSE_NOT_AUTHORIZED.into(),
                        b"swarm revoked or lease expired",
                    );
                }
            },
        ))
    } else {
        None
    };

    let (send, recv) = conn
        .open_bi()
        .await
        .map_err(|err| closed_error(&conn).unwrap_or(DialError::Unreachable(err.to_string())))?;
    watch_path(state, conn.clone());
    Ok(MuxStream { endpoint, conn, send, recv, _lease: lease_handle })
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

/// Reports each change of the selected path on stderr, and records the direct address the
/// connection settles on, so the next dial tries it first.
fn watch_path(state: Arc<StateDir>, conn: Connection) {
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
                eprintln!("{PATH_REPORT_PREFIX}{kind}");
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
