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
use iroh::{Endpoint, EndpointId, endpoint::Connection};
use tokio::{net::UnixListener, process::Command};

use crate::{
    admin,
    control::{
        ControlClient, LeaseConfig, LeaseEvent, LeaseWatcherHandle, RevokeReason,
        spawn_lease_watcher,
    },
    dial,
    endpoint::{self, ADMIN_ALPN, MUX_ALPN, Relay},
    sleep::{DEFAULT_KEEP_AWAKE, SleepInhibitor},
    state::{StateDir, write_private},
    swarm::{Role, VerifiedSwarm, load_state_swarm},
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

    fn merge_and_admit(
        &self,
        verified: VerifiedSwarm,
        remote: EndpointId,
        sent_at: Instant,
        ttl: Duration,
    ) -> bool {
        self.merge_and_admit_with_role(verified, remote, sent_at, ttl, false)
    }

    pub(crate) fn merge_and_admit_admin(
        &self,
        verified: VerifiedSwarm,
        remote: EndpointId,
        sent_at: Instant,
        ttl: Duration,
    ) -> bool {
        self.merge_and_admit_with_role(verified, remote, sent_at, ttl, true)
    }

    fn merge_and_admit_with_role(
        &self,
        verified: VerifiedSwarm,
        remote: EndpointId,
        sent_at: Instant,
        ttl: Duration,
        require_admin: bool,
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
        let peer_allowed = if require_admin {
            latest.members.get(&remote).is_some_and(|m| m.role == Role::Admin)
        } else {
            latest.is_member(&remote)
        };
        self_serves && peer_allowed && sent_at + ttl > Instant::now()
    }

    /// Returns `true` when the lease transitioned from invalid back to valid.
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
                        .filter(|(peer, _)| !self_serves || !latest.is_member(peer))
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
    ino: u64,
}

impl Drop for DialProxySocketCleanup {
    fn drop(&mut self) {
        if let Ok(meta) = std::fs::symlink_metadata(&self.path)
            && meta.ino() == self.ino
        {
            let _ = std::fs::remove_file(&self.path);
            let _ = std::fs::remove_file(&self.ready_path);
        }
    }
}

pub struct Host {
    endpoint: Endpoint,
    state: Arc<StateDir>,
    gate: SessionGate,
    lease: LeaseConfig,
    sleep: SleepInhibitor,
    _watcher: Option<LeaseWatcherHandle>,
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
        let endpoint = match port {
            Some(p) => {
                endpoint::bind_with_port(&state, &[MUX_ALPN, ADMIN_ALPN], Relay::Configured, Some(p))
                    .await?
            }
            None => {
                let mut bound = None;
                for candidate in endpoint::DEFAULT_SERVE_PORT_START..=endpoint::DEFAULT_SERVE_PORT_END {
                    if std::net::UdpSocket::bind((std::net::Ipv4Addr::UNSPECIFIED, candidate)).is_err() {
                        continue;
                    }
                    match endpoint::bind_with_port(
                        &state,
                        &[MUX_ALPN, ADMIN_ALPN],
                        Relay::Configured,
                        Some(candidate),
                    )
                    .await
                    {
                        Ok(ep) => {
                            bound = Some(ep);
                            break;
                        }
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
                match bound {
                    Some(ep) => ep,
                    None => endpoint::bind(&state, &[MUX_ALPN, ADMIN_ALPN], Relay::Configured).await?,
                }
            }
        };
        Self::finish_bind(state, endpoint, LeaseConfig::default())
    }

    pub async fn bind_with_lease_config(state: Arc<StateDir>, lease: LeaseConfig) -> Result<Self> {
        Self::bind_with_relay_and_lease(state, Relay::Configured, lease).await
    }

    pub async fn bind_with_relay_and_lease(
        state: Arc<StateDir>,
        relay: Relay,
        lease: LeaseConfig,
    ) -> Result<Self> {
        let endpoint = endpoint::bind(&state, &[MUX_ALPN, ADMIN_ALPN], relay).await?;
        Self::finish_bind(state, endpoint, lease)
    }

    fn finish_bind(state: Arc<StateDir>, endpoint: Endpoint, lease: LeaseConfig) -> Result<Self> {
        let self_id = endpoint.id();

        let (dial_proxy_listener, dial_proxy_cleanup) = bind_dial_proxy_socket(&state)?;
        let ready = format!("{}\n", crate::build_version());
        write_private(&state.path("serve-ready"), ready.as_bytes())
            .context("writing serve-ready marker")?;

        let initial = load_state_swarm(&state).ok().flatten();
        let gate = SessionGate::new(self_id, initial);
        let gate_cb = gate.clone();
        let ep_cb = endpoint.clone();
        let watcher = spawn_lease_watcher(state.clone(), lease, None, None, move |ev| {
            if gate_cb.on_watcher_event(ev) {
                let ep = ep_cb.clone();
                tokio::spawn(async move {
                    ep.network_change().await;
                });
            }
        });

        Ok(Self {
            endpoint,
            state,
            gate,
            lease,
            sleep: SleepInhibitor::new(DEFAULT_KEEP_AWAKE),
            _watcher: Some(watcher),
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
        let _watcher = self._watcher;
        let _dial_proxy_cleanup = self._dial_proxy_cleanup;
        let dial_proxy_task = self.dial_proxy_listener.map(|listener| {
            let endpoint = self.endpoint.clone();
            let state = self.state.clone();
            tokio::spawn(async move {
                loop {
                    match listener.accept().await {
                        Ok((stream, _)) => {
                            let ep = endpoint.clone();
                            let st = state.clone();
                            tokio::spawn(dial::serve_dial_proxy_stream(ep, st, lease, stream));
                        }
                        Err(err) => {
                            eprintln!("cterm-net: dial proxy accept error: {err}");
                            tokio::time::sleep(Duration::from_millis(50)).await;
                        }
                    }
                }
            })
        });
        while let Some(incoming) = self.endpoint.accept().await {
            let state = self.state.clone();
            let mux_exe = mux_exe.clone();
            let gate = gate.clone();
            let sleep = sleep.clone();
            tokio::spawn(async move {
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
        if let Some(task) = dial_proxy_task {
            task.abort();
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
        eprintln!("cterm-net: refused {remote}: not active in committed swarm");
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

        // Once /watch recovers and emits LeaseValid, admission is restored.
        gate.on_watcher_event(LeaseEvent::LeaseValid);
        assert!(gate.merge_and_admit(
            swarm,
            peer_key.public(),
            Instant::now(),
            Duration::from_secs(30)
        ));
    }
}
