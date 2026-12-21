//! `cterm-net serve`: accepts connections from paired devices and hands each one to
//! `cterm-mux proxy`, exactly as sshd does for the SSH transport. Unknown devices are closed
//! right after the handshake, before anything is started.

use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use anyhow::{Context, Result};
use iroh::{Endpoint, EndpointId, Watcher, endpoint::Connection};
use tokio::process::Command;

use crate::{
    control::{
        ControlClient, LeaseConfig, LeaseEvent, LeaseWatcherHandle, RevokeReason,
        spawn_lease_watcher,
    },
    endpoint::{self, MUX_ALPN, PAIR_ALPN, Relay},
    pair,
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
struct SessionGate {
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

    fn register(&self, remote: EndpointId, conn: Connection) -> ConnGuard {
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
        self_serves
            && latest.is_member(&remote)
            && sent_at + ttl > Instant::now()
    }

    fn on_watcher_event(&self, event: LeaseEvent) {
        let to_close: Vec<(Connection, &'static [u8])> = {
            let mut g = self.inner.lock().expect("session gate lock");
            match event {
                LeaseEvent::Updated(swarm) => {
                    if g.latest.as_ref().is_none_or(|cur| swarm.epoch > cur.epoch) {
                        g.latest = Some(swarm);
                    }
                    let Some(latest) = g.latest.as_ref() else {
                        return;
                    };
                    let self_serves = latest.members.get(&self.self_id).is_some_and(|m| m.serves);
                    g.active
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
                        .collect()
                }
                LeaseEvent::Revoked(reason) => {
                    g.lease_valid = false;
                    let msg: &'static [u8] = match reason {
                        RevokeReason::SelfRevoked => b"host revoked from swarm",
                        RevokeReason::PeerRevoked(_) => b"peer revoked from swarm",
                        RevokeReason::LeaseExpired(_) => b"relay freshness lease expired",
                    };
                    g.active.values().map(|(_, conn)| (conn.clone(), msg)).collect()
                }
                LeaseEvent::LeaseValid => {
                    g.lease_valid = true;
                    Vec::new()
                }
            }
        };
        for (conn, reason) in to_close {
            conn.close(CLOSE_NOT_AUTHORIZED.into(), reason);
        }
    }
}

struct ConnGuard {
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

pub struct Host {
    endpoint: Endpoint,
    state: Arc<StateDir>,
    gate: SessionGate,
    lease: LeaseConfig,
    _watcher: Option<LeaseWatcherHandle>,
}

impl Host {
    /// Binds this machine's endpoint for serving and keeps `serve-addrs` (the direct addresses
    /// pairing codes advertise) current.
    pub async fn bind(state: Arc<StateDir>) -> Result<Self> {
        Self::bind_with_lease_config(state, LeaseConfig::default()).await
    }

    pub async fn bind_with_lease_config(state: Arc<StateDir>, lease: LeaseConfig) -> Result<Self> {
        let endpoint = endpoint::bind(&state, &[MUX_ALPN, PAIR_ALPN], Relay::Configured).await?;
        let self_id = endpoint.id();
        let watcher_state = state.clone();
        let mut addrs = endpoint.watch_addr();
        tokio::spawn(async move {
            loop {
                let text: String = addrs
                    .get()
                    .ip_addrs()
                    .map(|addr| format!("{addr}\n"))
                    .collect();
                if let Err(err) = write_private(&watcher_state.path("serve-addrs"), text.as_bytes()) {
                    eprintln!("cterm-net: writing serve-addrs: {err:#}");
                }
                if addrs.updated().await.is_err() {
                    return;
                }
            }
        });

        let swarm_enabled = state.is_swarm_enabled().unwrap_or(true);
        let initial = if swarm_enabled { load_state_swarm(&state).ok().flatten() } else { None };
        let gate = SessionGate::new(self_id, initial);
        let watcher = if swarm_enabled {
            let gate_cb = gate.clone();
            Some(spawn_lease_watcher(state.clone(), lease, None, None, move |ev| {
                gate_cb.on_watcher_event(ev);
            }))
        } else {
            None
        };

        Ok(Self { endpoint, state, gate, lease, _watcher: watcher })
    }

    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    /// Serves until the endpoint closes. Each mux connection runs `mux_exe proxy`.
    pub async fn run(self, mux_exe: PathBuf) -> Result<()> {
        let mux_exe = Arc::new(mux_exe);
        let gate = self.gate;
        let lease = self.lease;
        let _watcher = self._watcher;
        while let Some(incoming) = self.endpoint.accept().await {
            let state = self.state.clone();
            let mux_exe = mux_exe.clone();
            let gate = gate.clone();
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
                    MUX_ALPN => serve_mux(&state, &gate, lease, conn, &mux_exe).await,
                    PAIR_ALPN => pair::accept(&state, conn).await,
                    _ => Ok(()),
                };
                if let Err(err) = result {
                    eprintln!("cterm-net: {remote}: {err:#}");
                }
            });
        }
        Ok(())
    }
}

async fn serve_mux(
    state: &StateDir,
    gate: &SessionGate,
    lease: LeaseConfig,
    conn: Connection,
    mux_exe: &Path,
) -> Result<()> {
    let remote = conn.remote_id();
    let _guard = gate.register(remote, conn.clone());

    let swarm_enabled = match state.is_swarm_enabled() {
        Ok(true) => true,
        Ok(false) => {
            if std::fs::symlink_metadata(state.path("swarm.log")).is_ok() {
                eprintln!("cterm-net: refused {remote}: ambiguous mixed state (swarm.log without swarm.enabled)");
                conn.close(CLOSE_NOT_AUTHORIZED.into(), b"ambiguous swarm state");
                return Ok(());
            }
            false
        }
        Err(err) => {
            eprintln!("cterm-net: refused {remote}: swarm marker unreadable: {err:#}");
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm state unavailable");
            return Ok(());
        }
    };

    let (mut send, mut recv) = if swarm_enabled {
        // Wait for the bi-stream first so delayed opens are still gated right before mux spawn.
        let stream = match tokio::time::timeout(Duration::from_secs(15), conn.accept_bi()).await {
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
        stream
    } else {
        if !state.is_authorized(&remote)? {
            eprintln!("cterm-net: refused {remote}: not in authorized_devices");
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"device not authorized");
            return Ok(());
        }
        let stream = conn.accept_bi().await.context("waiting for the mux stream")?;
        // Recheck immediately before spawning `cterm-mux proxy` so a legacy connection that
        // waited across swarm cutover or revocation cannot open a terminal.
        if state.is_swarm_enabled().unwrap_or(true)
            || std::fs::symlink_metadata(state.path("swarm.log")).is_ok()
            || !state.is_authorized(&remote).unwrap_or(false)
        {
            eprintln!("cterm-net: refused {remote}: authorization changed before mux start");
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"device not authorized");
            return Ok(());
        }
        stream
    };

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
