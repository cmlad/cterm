//! `cterm-net serve`: accepts connections from paired devices and hands each one to
//! `cterm-mux proxy`, exactly as sshd does for the SSH transport. Unknown devices are closed
//! right after the handshake, before anything is started.

use std::{
    collections::HashMap,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use anyhow::{Context, Result};
use iroh::{Endpoint, EndpointId, Watcher, endpoint::Connection};
use tokio::{net::UnixListener, process::Command};

use crate::{
    admin,
    control::{
        ControlClient, LeaseConfig, LeaseEvent, LeaseWatcherHandle, RevokeReason,
        spawn_lease_watcher,
    },
    dial,
    endpoint::{self, ADMIN_ALPN, MUX_ALPN, Relay},
    sleep::{DEFAULT_KEEP_AWAKE, SleepInhibitor, WakeMonitor},
    state::{StateDir, write_private},
    swarm::{VerifiedSwarm, load_state_swarm},
};

/// Application close code: the device is not authorized or was revoked.
pub const CLOSE_NOT_AUTHORIZED: u32 = 1;
/// Application close code: the host could not start `cterm-mux proxy`.
pub const CLOSE_MUX_FAILED: u32 = 2;

struct SessionGateState {
    latest: Option<VerifiedSwarm>,
    lease_valid: bool,
    active: HashMap<u64, (EndpointId, Connection)>,
    next_id: u64,
}

#[derive(Clone)]
pub(crate) struct SessionGate {
    self_id: EndpointId,
    inner: Arc<Mutex<SessionGateState>>,
}

impl SessionGate {
    fn new(self_id: EndpointId, initial: Option<VerifiedSwarm>) -> Self {
        let lease_valid = initial.is_some();
        Self {
            self_id,
            inner: Arc::new(Mutex::new(SessionGateState {
                latest: initial,
                lease_valid,
                active: HashMap::new(),
                next_id: 1,
            })),
        }
    }

    pub(crate) fn register(&self, remote: EndpointId, conn: Connection) -> ConnGuard {
        let mut g = self.inner.lock().expect("session gate lock");
        let id = g.next_id;
        g.next_id += 1;
        g.active.insert(id, (remote, conn));
        ConnGuard { gate: self.clone(), id }
    }

    pub(crate) fn merge_and_admit(
        &self,
        verified: VerifiedSwarm,
        remote: EndpointId,
        sent_at: Instant,
        ttl: Duration,
    ) -> bool {
        let mut g = self.inner.lock().expect("session gate lock");
        let should_replace = match g.latest.as_ref() {
            None => true,
            Some(cur) => verified.epoch > cur.epoch,
        };
        if should_replace {
            g.latest = Some(verified);
        }
        if !g.lease_valid {
            return false;
        }
        let Some(latest) = g.latest.as_ref() else {
            return false;
        };
        let self_serves = latest.members.get(&self.self_id).is_some_and(|m| m.serves);
        let peer_allowed = latest.is_admin(&remote);
        self_serves && peer_allowed && sent_at + ttl > Instant::now()
    }

    /// Returns `true` when the relay connection should be refreshed (after a watch reconnect or
    /// recovery from an expired lease).
    fn on_watcher_event(&self, event: LeaseEvent) -> bool {
        let (to_close, recovered): (Vec<(Connection, &'static [u8])>, bool) = {
            let mut g = self.inner.lock().expect("session gate lock");
            match event {
                LeaseEvent::Updated(swarm) => {
                    if g.latest.as_ref().is_none_or(|cur| swarm.epoch > cur.epoch) {
                        g.latest = Some(swarm);
                    }
                    let Some(latest) = g.latest.as_ref() else {
                        return false;
                    };
                    let self_serves = latest.members.get(&self.self_id).is_some_and(|m| m.serves);
                    let list = g
                        .active
                        .values()
                        .filter(|(peer, _)| !self_serves || !latest.is_admin(peer))
                        .map(|(_, conn)| {
                            let reason: &'static [u8] = if !self_serves {
                                b"host disabled serving"
                            } else {
                                b"swarm member revoked"
                            };
                            (conn.clone(), reason)
                        })
                        .collect();
                    (list, false)
                }
                LeaseEvent::Revoked(reason) => {
                    g.lease_valid = false;
                    let msg: &'static [u8] = match reason {
                        RevokeReason::SelfRevoked => b"host revoked from swarm",
                        RevokeReason::PeerRevoked(_) => b"peer revoked from swarm",
                        RevokeReason::LeaseExpired(_) => b"relay freshness lease expired",
                    };
                    (g.active.values().map(|(_, conn)| (conn.clone(), msg)).collect(), false)
                }
                LeaseEvent::Reconnected => {
                    g.lease_valid = true;
                    (Vec::new(), true)
                }
                LeaseEvent::LeaseValid => {
                    let was_invalid = !g.lease_valid;
                    g.lease_valid = true;
                    (Vec::new(), was_invalid)
                }
            }
        };
        for (conn, reason) in to_close {
            conn.close(CLOSE_NOT_AUTHORIZED.into(), reason);
        }
        recovered
    }
}

pub(crate) struct ConnGuard {
    gate: SessionGate,
    id: u64,
}

impl Drop for ConnGuard {
    fn drop(&mut self) {
        if let Ok(mut g) = self.gate.inner.lock() {
            g.active.remove(&self.id);
        }
    }
}

struct DialProxySocketCleanup {
    path: PathBuf,
    ready_path: PathBuf,
    pid_path: PathBuf,
    ino: u64,
}

impl Drop for DialProxySocketCleanup {
    fn drop(&mut self) {
        if let Ok(meta) = std::fs::symlink_metadata(&self.path)
            && meta.ino() == self.ino
        {
            let _ = std::fs::remove_file(&self.path);
            let _ = std::fs::remove_file(&self.ready_path);
            let _ = std::fs::remove_file(&self.pid_path);
        }
    }
}

#[derive(Clone, Copy, Debug)]
enum BindPortPolicy {
    /// Ephemeral OS-assigned port (used by tests and `Host::bind`).
    Ephemeral,
    /// Explicit port (`Some(p)` where `p != 0`), or default `40002..=40016` range (`None`).
    Serve(Option<u16>),
}

async fn bind_host_endpoint(
    state: &StateDir,
    relay: Relay,
    policy: BindPortPolicy,
) -> Result<Endpoint> {
    match policy {
        BindPortPolicy::Ephemeral => endpoint::bind(state, &[MUX_ALPN, ADMIN_ALPN], relay).await,
        BindPortPolicy::Serve(Some(p)) => {
            endpoint::bind_with_port(state, &[MUX_ALPN, ADMIN_ALPN], relay, Some(p)).await
        }
        BindPortPolicy::Serve(None) => {
            for candidate in endpoint::DEFAULT_SERVE_PORT_START..=endpoint::DEFAULT_SERVE_PORT_END {
                if std::net::UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, candidate)).is_err() {
                    continue;
                }
                match endpoint::bind_with_port(state, &[MUX_ALPN, ADMIN_ALPN], relay, Some(candidate))
                    .await
                {
                    Ok(ep) => return Ok(ep),
                    Err(err) => {
                        // Non-address-in-use errors (e.g. missing relay) should fail immediately.
                        let addr_in_use = err
                            .chain()
                            .filter_map(|e| e.downcast_ref::<std::io::Error>())
                            .any(|io| io.kind() == std::io::ErrorKind::AddrInUse);
                        if !addr_in_use {
                            return Err(err);
                        }
                    }
                }
            }
            endpoint::bind(state, &[MUX_ALPN, ADMIN_ALPN], relay).await
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum RebindKind {
    StalledDial,
    Soft,
    Wake,
}

impl RebindKind {
    fn max_priority(self, other: Self) -> Self {
        match (self, other) {
            (Self::Wake, _) | (_, Self::Wake) => Self::Wake,
            (Self::Soft, _) | (_, Self::Soft) => Self::Soft,
            (Self::StalledDial, Self::StalledDial) => Self::StalledDial,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::StalledDial => "stalled dial",
            Self::Soft => "relay reconnect",
            Self::Wake => "wake",
        }
    }
}

pub(crate) struct RebindRequest {
    kind: RebindKind,
    done: Option<tokio::sync::oneshot::Sender<()>>,
}

struct SharedEndpointInner {
    endpoint: Endpoint,
    generation: u64,
    active_sessions: usize,
    rebinding: bool,
}

pub(crate) struct ActiveSessionGuard(Arc<Mutex<SharedEndpointInner>>);

impl Drop for ActiveSessionGuard {
    fn drop(&mut self) {
        let mut inner = self.0.lock().expect("shared endpoint lock");
        inner.active_sessions = inner.active_sessions.saturating_sub(1);
    }
}

#[derive(Clone)]
pub(crate) struct SharedEndpoint {
    inner: Arc<Mutex<SharedEndpointInner>>,
    rebind_tx: tokio::sync::mpsc::UnboundedSender<RebindRequest>,
    rebind_gen: tokio::sync::watch::Receiver<u64>,
}

impl SharedEndpoint {
    pub(crate) fn current(&self) -> (Endpoint, u64) {
        let inner = self.inner.lock().expect("shared endpoint lock");
        (inner.endpoint.clone(), inner.generation)
    }

    /// Waits briefly if a rebind is currently in progress so a dial doesn't race against `old.close()`.
    pub(crate) async fn current_ready(&self, wait: Duration) -> (Endpoint, u64) {
        let (rebinding, gen_before) = {
            let inner = self.inner.lock().expect("shared endpoint lock");
            (inner.rebinding, inner.generation)
        };
        if rebinding {
            let mut rx = self.rebind_gen.clone();
            let _ = tokio::time::timeout(wait, rx.wait_for(|&g| g != gen_before)).await;
        }
        self.current()
    }

    pub(crate) fn enter_session(&self) -> ActiveSessionGuard {
        let mut inner = self.inner.lock().expect("shared endpoint lock");
        inner.active_sessions += 1;
        ActiveSessionGuard(Arc::clone(&self.inner))
    }

    pub(crate) fn has_active_sessions(&self) -> bool {
        self.inner.lock().expect("shared endpoint lock").active_sessions > 0
    }

    /// Requests that `serve` rebind its endpoint when no active sessions would be disrupted,
    /// waiting up to `wait` for this specific request to complete before returning the latest endpoint.
    pub(crate) async fn request_idle_rebind(&self, wait: Duration) -> (Endpoint, u64) {
        if self.has_active_sessions() {
            return self.current();
        }
        let (tx, rx) = tokio::sync::oneshot::channel();
        if self
            .rebind_tx
            .send(RebindRequest { kind: RebindKind::StalledDial, done: Some(tx) })
            .is_ok()
        {
            let _ = tokio::time::timeout(wait, rx).await;
        }
        self.current()
    }
}

pub struct Host {
    endpoint: Endpoint,
    state: Arc<StateDir>,
    relay: Relay,
    port_policy: BindPortPolicy,
    gate: SessionGate,
    lease: LeaseConfig,
    sleep: SleepInhibitor,
    _watcher: Option<Arc<LeaseWatcherHandle>>,
    _wake_monitor: Option<WakeMonitor>,
    rebind_tx: tokio::sync::mpsc::UnboundedSender<RebindRequest>,
    rebind_rx: tokio::sync::mpsc::UnboundedReceiver<RebindRequest>,
    dial_proxy_listener: Option<UnixListener>,
    _dial_proxy_cleanup: Option<DialProxySocketCleanup>,
}

impl Host {
    /// Binds this machine's endpoint on an ephemeral UDP port for serving and creates the
    /// `serve-ready` marker once the local dial-proxy Unix socket is listening.
    pub async fn bind(state: Arc<StateDir>) -> Result<Self> {
        Self::bind_with_lease_config(state, LeaseConfig::default()).await
    }

    /// Binds for production `cterm-net serve`: uses `port` if explicitly specified (`0` =
    /// ephemeral), otherwise tries `DEFAULT_SERVE_PORT_START..=DEFAULT_SERVE_PORT_END`
    /// (`40002..=40016`) and falls back to an ephemeral port if all are in use.
    pub async fn bind_with_port(state: Arc<StateDir>, port: Option<u16>) -> Result<Self> {
        let policy = BindPortPolicy::Serve(port);
        let endpoint = bind_host_endpoint(&state, Relay::Configured, policy).await?;
        Self::finish_bind(state, endpoint, Relay::Configured, policy, LeaseConfig::default())
    }

    pub async fn bind_with_lease_config(state: Arc<StateDir>, lease: LeaseConfig) -> Result<Self> {
        Self::bind_with_relay_and_lease(state, Relay::Configured, lease).await
    }

    pub async fn bind_with_relay_and_lease(
        state: Arc<StateDir>,
        relay: Relay,
        lease: LeaseConfig,
    ) -> Result<Self> {
        let policy = BindPortPolicy::Ephemeral;
        let endpoint = bind_host_endpoint(&state, relay, policy).await?;
        Self::finish_bind(state, endpoint, relay, policy, lease)
    }

    fn finish_bind(
        state: Arc<StateDir>,
        endpoint: Endpoint,
        relay: Relay,
        port_policy: BindPortPolicy,
        lease: LeaseConfig,
    ) -> Result<Self> {
        let self_id = endpoint.id();

        let (dial_proxy_listener, dial_proxy_cleanup) = bind_dial_proxy_socket(&state)?;
        let pid = format!("{}\n", std::process::id());
        write_private(&state.path("serve.pid"), pid.as_bytes())
            .context("writing serve.pid marker")?;
        let ready = format!("{}\n", crate::build_version());
        write_private(&state.path("serve-ready"), ready.as_bytes())
            .context("writing serve-ready marker")?;

        let initial = load_state_swarm(&state).ok().flatten();
        let gate = SessionGate::new(self_id, initial);
        let (rebind_tx, rebind_rx) = tokio::sync::mpsc::unbounded_channel::<RebindRequest>();

        let gate_cb = gate.clone();
        let watch_rebind_tx = rebind_tx.clone();
        let watcher = Arc::new(spawn_lease_watcher(
            state.clone(),
            lease,
            None,
            None,
            move |ev| {
                if gate_cb.on_watcher_event(ev) {
                    let _ = watch_rebind_tx
                        .send(RebindRequest { kind: RebindKind::Soft, done: None });
                }
            },
        ));

        let wake_watcher = Arc::clone(&watcher);
        let wake_rebind_tx = rebind_tx.clone();
        let wake_monitor = WakeMonitor::start(move || {
            eprintln!("cterm-net: system wake detected, reconnecting to relay");
            wake_watcher.notify_wake();
            let _ = wake_rebind_tx.send(RebindRequest { kind: RebindKind::Wake, done: None });
        });

        Ok(Self {
            endpoint,
            state,
            relay,
            port_policy,
            gate,
            lease,
            sleep: SleepInhibitor::new(DEFAULT_KEEP_AWAKE),
            _watcher: Some(watcher),
            _wake_monitor: Some(wake_monitor),
            rebind_tx,
            rebind_rx,
            dial_proxy_listener: Some(dial_proxy_listener),
            _dial_proxy_cleanup: Some(dial_proxy_cleanup),
        })
    }

    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    /// Serves until the endpoint closes. Each mux connection runs `mux_exe proxy`.
    pub async fn run(self, mux_exe: PathBuf) -> Result<()> {
        let mux_exe = Arc::new(mux_exe);
        let gate = self.gate;
        let lease = self.lease;
        let sleep = self.sleep;
        let relay = self.relay;
        let port_policy = self.port_policy;
        let rebind_tx = self.rebind_tx;
        let mut rebind_rx = self.rebind_rx;
        let _watcher = self._watcher;
        let _wake_monitor = self._wake_monitor;
        let _dial_proxy_cleanup = self._dial_proxy_cleanup;
        let shared_inner = Arc::new(Mutex::new(SharedEndpointInner {
            endpoint: self.endpoint.clone(),
            generation: 0,
            active_sessions: 0,
            rebinding: false,
        }));
        let (rebind_gen_tx, rebind_gen_rx) = tokio::sync::watch::channel(0u64);
        let shared_endpoint = SharedEndpoint {
            inner: Arc::clone(&shared_inner),
            rebind_tx,
            rebind_gen: rebind_gen_rx,
        };
        let mut endpoint = self.endpoint;
        let mut last_rebind: Option<Instant> = None;
        let dial_proxy_task = self.dial_proxy_listener.map(|listener| {
            let shared = shared_endpoint.clone();
            let state = self.state.clone();
            tokio::spawn(async move {
                loop {
                    match listener.accept().await {
                        Ok((stream, _)) => {
                            let shared = shared.clone();
                            let st = state.clone();
                            tokio::spawn(dial::serve_dial_proxy_stream(shared, st, lease, stream));
                        }
                        Err(err) => {
                            eprintln!("cterm-net: dial proxy accept error: {err}");
                            tokio::time::sleep(Duration::from_millis(50)).await;
                        }
                    }
                }
            })
        });
        let mut fatal_err: Option<anyhow::Error> = None;
        loop {
            tokio::select! {
                incoming = endpoint.accept() => {
                    let Some(incoming) = incoming else { break; };
                    let state = self.state.clone();
                    let mux_exe = mux_exe.clone();
                    let gate = gate.clone();
                    let sleep = sleep.clone();
                    // Reserve an active-session slot synchronously before spawning so a queued
                    // `StalledDial` rebind cannot close `endpoint` underneath an incoming session
                    // (mux or admin).
                    let session = shared_endpoint.enter_session();
                    tokio::spawn(async move {
                        let _session = session;
                        let conn = match incoming.accept() {
                            Ok(accepting) => match accepting.await {
                                Ok(conn) => conn,
                                Err(err) => return eprintln!("cterm-net: handshake failed: {err}"),
                            },
                            Err(err) => return eprintln!("cterm-net: accept failed: {err}"),
                        };
                        let remote = conn.remote_id();
                        let result = match conn.alpn() {
                            MUX_ALPN => serve_mux(&state, &gate, &sleep, lease, conn, &mux_exe).await,
                            ADMIN_ALPN => admin::serve_admin(&state, &gate, lease, conn, &mux_exe).await,
                            _ => Ok(()),
                        };
                        if let Err(err) = result {
                            eprintln!("cterm-net: {remote}: {err:#}");
                        }
                    });
                }
                Some(first) = rebind_rx.recv() => {
                    let mut kind = first.kind;
                    let mut waiters = Vec::new();
                    if let Some(tx) = first.done {
                        waiters.push(tx);
                    }
                    while let Ok(more) = rebind_rx.try_recv() {
                        kind = kind.max_priority(more.kind);
                        if let Some(tx) = more.done {
                            waiters.push(tx);
                        }
                    }
                    if relay == Relay::Off {
                        endpoint.network_change().await;
                        for tx in waiters {
                            let _ = tx.send(());
                        }
                        continue;
                    }
                    match kind {
                        RebindKind::StalledDial => {
                            let skip = {
                                let mut inner = shared_inner.lock().expect("shared endpoint lock");
                                if inner.active_sessions > 0
                                    || last_rebind.is_some_and(|t| t.elapsed() < Duration::from_secs(10))
                                {
                                    true
                                } else {
                                    inner.rebinding = true;
                                    false
                                }
                            };
                            if skip {
                                let _ = tokio::time::timeout(
                                    Duration::from_secs(2),
                                    endpoint.network_change(),
                                )
                                .await;
                                for tx in waiters {
                                    let _ = tx.send(());
                                }
                                continue;
                            }
                        }
                        RebindKind::Soft => {
                            endpoint.network_change().await;
                            let connected = endpoint
                                .home_relay_status()
                                .get()
                                .iter()
                                .any(|s| s.is_connected());
                            if connected
                                && last_rebind.is_some_and(|t| t.elapsed() < Duration::from_secs(5))
                            {
                                for tx in waiters {
                                    let _ = tx.send(());
                                }
                                continue;
                            }
                            shared_inner.lock().expect("shared endpoint lock").rebinding = true;
                        }
                        RebindKind::Wake => {
                            shared_inner.lock().expect("shared endpoint lock").rebinding = true;
                        }
                    }
                    // Close the old endpoint so any half-open :40000 relay TCP socket (which iroh's
                    // ActiveRelayActor would otherwise retain on the same local IP) is dropped
                    // immediately, then bind a fresh Endpoint with the same node key.
                    let old = endpoint.clone();
                    let _ = tokio::time::timeout(Duration::from_secs(2), old.close()).await;
                    let mut bind_res = bind_host_endpoint(&self.state, relay, port_policy).await;
                    if bind_res.is_err() {
                        for _ in 0..3 {
                            tokio::time::sleep(Duration::from_millis(200)).await;
                            bind_res = bind_host_endpoint(&self.state, relay, port_policy).await;
                            if bind_res.is_ok() {
                                break;
                            }
                        }
                    }
                    match bind_res {
                        Ok(new_ep) => {
                            let next_gen = {
                                let mut inner = shared_inner.lock().expect("shared endpoint lock");
                                inner.endpoint = new_ep.clone();
                                inner.generation = inner.generation.wrapping_add(1);
                                inner.rebinding = false;
                                inner.generation
                            };
                            endpoint = new_ep;
                            last_rebind = Some(Instant::now());
                            let _ = rebind_gen_tx.send(next_gen);
                            for tx in waiters {
                                let _ = tx.send(());
                            }
                            eprintln!(
                                "cterm-net: rebound endpoint ({}) to refresh relay connection",
                                kind.label()
                            );
                        }
                        Err(err) => {
                            let next_gen = {
                                let mut inner = shared_inner.lock().expect("shared endpoint lock");
                                inner.generation = inner.generation.wrapping_add(1);
                                inner.rebinding = false;
                                inner.generation
                            };
                            let _ = rebind_gen_tx.send(next_gen);
                            for tx in waiters {
                                let _ = tx.send(());
                            }
                            eprintln!(
                                "cterm-net: failed to rebind endpoint ({}): {err:#}",
                                kind.label()
                            );
                            fatal_err = Some(err.context("rebinding endpoint"));
                            break;
                        }
                    }
                }
            }
        }
        if let Some(task) = dial_proxy_task {
            task.abort();
        }
        if let Some(err) = fatal_err {
            return Err(err);
        }
        Ok(())
    }
}

fn bind_dial_proxy_socket(state: &StateDir) -> Result<(UnixListener, DialProxySocketCleanup)> {
    let sock_path = state.dial_proxy_socket_path();
    let _ = std::fs::remove_file(&sock_path);
    let listener = UnixListener::bind(&sock_path)
        .with_context(|| format!("binding dial proxy {}", sock_path.display()))?;
    std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o600))
        .with_context(|| format!("chmod {}", sock_path.display()))?;
    let meta = std::fs::symlink_metadata(&sock_path)
        .with_context(|| format!("stat {}", sock_path.display()))?;
    let cleanup = DialProxySocketCleanup {
        path: sock_path,
        ready_path: state.path("serve-ready"),
        pid_path: state.path("serve.pid"),
        ino: meta.ino(),
    };
    Ok((listener, cleanup))
}

async fn serve_mux(
    state: &StateDir,
    gate: &SessionGate,
    sleep: &SleepInhibitor,
    lease: LeaseConfig,
    conn: Connection,
    mux_exe: &Path,
) -> Result<()> {
    let remote = conn.remote_id();
    let _guard = gate.register(remote, conn.clone());

    // Wait for the bi-stream first so delayed opens are still gated right before mux spawn.
    let (mut send, mut recv) =
        match tokio::time::timeout(Duration::from_secs(15), conn.accept_bi()).await {
            Ok(Ok(pair)) => pair,
            Ok(Err(err)) => return Err(err).context("waiting for the mux stream"),
            Err(_) => {
                conn.close(CLOSE_NOT_AUTHORIZED.into(), b"mux stream open timed out");
                return Ok(());
            }
        };

    // Relay-ordered admission point immediately before spawning `cterm-mux proxy`.
    let local = match load_state_swarm(state) {
        Ok(Some(v)) => v,
        Ok(None) | Err(_) => {
            eprintln!("cterm-net: refused {remote}: local swarm.log unavailable");
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm state unavailable");
            return Ok(());
        }
    };
    let client = match ControlClient::from_swarm(state, &local) {
        Ok(c) => c,
        Err(err) => {
            eprintln!("cterm-net: refused {remote}: control client init: {err:#}");
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"relay control unavailable");
            return Ok(());
        }
    };
    let (verified, sent_at) = match client
        .freshness_check(state, Some(remote), Duration::from_secs(10))
        .await
    {
        Ok(res) => res,
        Err(err) => {
            eprintln!("cterm-net: refused {remote}: freshness check failed: {err}");
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm freshness check denied");
            return Ok(());
        }
    };
    if !gate.merge_and_admit(verified, remote, sent_at, lease.ttl) {
        eprintln!("cterm-net: refused {remote}: not an active swarm admin");
        conn.close(CLOSE_NOT_AUTHORIZED.into(), b"device not authorized");
        return Ok(());
    }

    let mut child = match Command::new(mux_exe)
        .arg("proxy")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(child) => child,
        Err(err) => {
            conn.close(CLOSE_MUX_FAILED.into(), b"cannot start cterm-mux");
            return Err(err).with_context(|| format!("starting {} proxy", mux_exe.display()));
        }
    };
    let _awake = sleep.session_started();
    eprintln!("cterm-net: {remote} attached");
    let mut child_in = child.stdin.take().expect("piped stdin");
    let mut child_out = child.stdout.take().expect("piped stdout");
    // Device → mux. Ends when the device finishes its stream or the connection drops; closing
    // the child's stdin then makes `cterm-mux proxy` exit.
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut recv, &mut child_in).await;
    });
    // Mux → device. Ends when `cterm-mux proxy` exits.
    let _ = tokio::io::copy(&mut child_out, &mut send).await;
    let _ = send.finish();
    up.abort();
    let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
    eprintln!("cterm-net: {remote} detached");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::swarm::{MemberRecord, RelayInfo, Role, create_genesis};
    use iroh::SecretKey;

    #[test]
    fn session_gate_denies_admission_when_watcher_lease_expired_even_if_freshness_succeeds() {
        let host_key = SecretKey::generate();
        let peer_key = SecretKey::generate();
        let relay = RelayInfo::from_der("https://127.0.0.1:40000".parse().unwrap(), &[1, 2, 3]);
        let swarm = create_genesis(
            &host_key,
            "host",
            true,
            relay,
            vec![MemberRecord {
                id: peer_key.public(),
                label: "peer".into(),
                role: Role::Admin,
                serves: true,
                color: None,
            }],
        )
        .unwrap();

        let gate = SessionGate::new(host_key.public(), Some(swarm.clone()));
        assert!(gate.merge_and_admit(
            swarm.clone(),
            peer_key.public(),
            Instant::now(),
            Duration::from_secs(30)
        ));

        // Simulate /watch stalling and firing LeaseExpired while one-shot freshness still succeeds.
        gate.on_watcher_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
            "watch stalled".into(),
        )));
        assert!(
            !gate.merge_and_admit(
                swarm.clone(),
                peer_key.public(),
                Instant::now(),
                Duration::from_secs(30)
            ),
            "serve must refuse new sessions while watcher lease is expired"
        );

        // Once /watch recovers and emits Reconnected followed by LeaseValid, admission is restored
        // and only a single reconnect trigger is returned (no duplicate rebind).
        assert!(gate.on_watcher_event(LeaseEvent::Reconnected));
        assert!(!gate.on_watcher_event(LeaseEvent::LeaseValid));
        assert!(gate.merge_and_admit(
            swarm,
            peer_key.public(),
            Instant::now(),
            Duration::from_secs(30)
        ));
    }

    #[test]
    fn session_gate_denies_non_admin_member() {
        let host_key = SecretKey::generate();
        let admin_key = SecretKey::generate();
        let linux_key = SecretKey::generate();
        let relay = RelayInfo::from_der("https://127.0.0.1:40000".parse().unwrap(), &[1, 2, 3]);
        let swarm = create_genesis(
            &host_key,
            "host",
            true,
            relay,
            vec![
                MemberRecord {
                    id: admin_key.public(),
                    label: "mac".into(),
                    role: Role::Admin,
                    serves: true,
                    color: None,
                },
                MemberRecord {
                    id: linux_key.public(),
                    label: "linux".into(),
                    role: Role::Member,
                    serves: true,
                    color: None,
                },
            ],
        )
        .unwrap();

        let gate = SessionGate::new(host_key.public(), Some(swarm.clone()));
        assert!(gate.merge_and_admit(
            swarm.clone(),
            admin_key.public(),
            Instant::now(),
            Duration::from_secs(30)
        ));
        assert!(
            !gate.merge_and_admit(
                swarm,
                linux_key.public(),
                Instant::now(),
                Duration::from_secs(30)
            ),
            "Role::Member (Linux destination host) must not be admitted on MUX_ALPN"
        );
    }
}
