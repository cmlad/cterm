//! `cterm-net relay`: the relay on the Linux box.
//!
//! It serves iroh's relay over HTTPS (TCP) and QUIC address discovery (UDP) on one port number,
//! both with a certificate root it generates for itself on first start. Clients pin that root (it travels in
//! pairing codes), so they verify the relay; the relay lets in only node ids listed in
//! `allowed`, each proven by the client signing the relay's challenge.

use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    num::NonZeroU32,
    path::Path,
    sync::{Arc, Mutex},
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use iroh::EndpointId;
use iroh_relay::server::{
    Access, AccessControl, CertConfig, ClientRateLimit, ClientRequest, ConnectionId, Limits,
    QuicConfig, RelayConfig, Server, ServerConfig, TlsConfig, clients::Clients,
};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio::{sync::Notify, task::JoinHandle};

use crate::{
    control::server::{RelaySwarmStore, spawn_control_server},
    state::{lock_file, read_private, try_lock_file_exclusive, write_private},
    swarm::{self, VerifiedSwarm},
};

/// The relay's port, for TCP (HTTPS) and UDP (QUIC address discovery) alike.
pub const DEFAULT_PORT: u16 = 40000;
/// Control-plane port offset (`relay_port + 1`, default `40001`).
pub use crate::control::CONTROL_PORT_OFFSET;

/// Running relay server + pinned HTTPS control listener (`relay_port + 1`).
pub struct RelayHandle {
    server: Option<Server>,
    control_addr: SocketAddr,
    control_shutdown: tokio::sync::watch::Sender<bool>,
    control_task: JoinHandle<()>,
    eviction_task: JoinHandle<()>,
    _relay_lock: std::fs::File,
}

impl RelayHandle {
    pub fn https_addr(&self) -> Option<SocketAddr> {
        self.server.as_ref().and_then(Server::https_addr)
    }

    pub fn quic_addr(&self) -> Option<SocketAddr> {
        self.server.as_ref().and_then(Server::quic_addr)
    }

    pub fn control_addr(&self) -> SocketAddr {
        self.control_addr
    }

    pub async fn join(&mut self) -> Result<()> {
        if let Some(server) = self.server.as_mut() {
            server.join().await??;
        }
        Ok(())
    }
}

impl Drop for RelayHandle {
    fn drop(&mut self) {
        let _ = self.control_shutdown.send(true);
        self.control_task.abort();
        self.eviction_task.abort();
        if let Some(server) = self.server.take()
            && let Ok(rt) = tokio::runtime::Handle::try_current()
        {
            rt.spawn(async move {
                let _ = server.shutdown().await;
            });
        }
    }
}

/// Starts the relay for clients reaching it at `ip`, with its certificates, `allowed`, and
/// optional swarm state in `dir` (created `0700`). HTTPS listens on TCP `listen`, QUIC address
/// discovery on UDP `listen`, and the swarm control server on TCP `listen.port() + 1`.
pub async fn spawn(ip: IpAddr, dir: &Path, listen: SocketAddr) -> Result<RelayHandle> {
    ensure_dir(dir)?;
    let relay_lock = try_lock_file_exclusive(&dir.join("relay.lock"))?
        .ok_or_else(|| anyhow!("another cterm-net relay is already running in {}", dir.display()))?;
    let tls = tls_config(dir, ip)?;
    let store = Arc::new(RelaySwarmStore::open(dir)?);
    let control_port = listen
        .port()
        .checked_add(CONTROL_PORT_OFFSET)
        .ok_or_else(|| anyhow!("relay control port overflow"))?;
    let control_listen = SocketAddr::new(listen.ip(), control_port);
    let (control_addr, control_shutdown, control_task) =
        spawn_control_server(control_listen, tls.clone(), store.clone()).await?;

    // Plain HTTP only answers the captive-portal probe; keep it off the network.
    let mut relay = RelayConfig::new(SocketAddr::from(([127, 0, 0, 1], 0)));
    relay.tls = Some(TlsConfig::new(listen, CertConfig::Manual { server_config: tls.clone() }));
    relay.access = Arc::new(Allowed { swarm: store.clone() });
    let mut limits = Limits::default();
    let mut rate = ClientRateLimit::new(NonZeroU32::new(8 * 1024 * 1024).expect("nonzero"));
    rate.max_burst_bytes = NonZeroU32::new(16 * 1024 * 1024);
    limits.client_rx = Some(rate);
    relay.limits = limits;
    let mut quic = QuicConfig::new(listen);
    quic.server_config = Some(tls);
    let mut config = ServerConfig::default();
    config.relay = Some(relay);
    config.quic = Some(quic);
    let server = match Server::spawn(config).await {
        Ok(server) => server,
        Err(err) => {
            let _ = control_shutdown.send(true);
            control_task.abort();
            return Err(err.into());
        }
    };
    // Keep the registry out of both the store and AccessControl: iroh's clients
    // own disconnect guards that already reference AccessControl.
    let clients = server.relay_service().expect("relay configured").clients().clone();
    let eviction_task = tokio::spawn(async move { store.relay_admissions.evict(&clients).await });
    Ok(RelayHandle {
        server: Some(server),
        control_addr,
        control_shutdown,
        control_task,
        eviction_task,
        _relay_lock: relay_lock,
    })
}

/// Write-once, serialized initialization of the relay's swarm log.
/// If `swarm.log` already exists, requires exact genesis match (`entries[0] == incoming.entries[0]`),
/// preserves a newer verified tip, and always ensures `swarm.enabled` is durably written.
pub fn init_swarm(dir: &Path, log_bytes: &[u8]) -> Result<VerifiedSwarm> {
    ensure_dir(dir)?;
    let incoming = swarm::verify_log(log_bytes, None).context("verifying incoming swarm.log")?;
    lock_file(&dir.join("swarm.lock"), || {
        let log_path = dir.join("swarm.log");
        // Reject live re-import into an already-initialized running relay (disk would diverge
        // from in-memory RelaySwarmStore). Initial genesis activation before swarm.log exists is allowed.
        if read_private(&log_path)?.is_some()
            && try_lock_file_exclusive(&dir.join("relay.lock"))?.is_none()
        {
            bail!("stop the running relay before importing a new swarm log");
        }
        let chosen = if let Some(existing_bytes) = read_private(&log_path)? {
            let existing = swarm::verify_log(&existing_bytes, None)
                .context("verifying existing relay swarm.log")?;
            if existing.entries.first() != incoming.entries.first() {
                bail!(
                    "relay is already initialized for a different swarm ({} != {})",
                    existing.swarm_id,
                    incoming.swarm_id
                );
            }
            if existing.epoch >= incoming.epoch {
                if existing.entries.get(..incoming.entries.len()) != Some(incoming.entries.as_slice()) {
                    bail!("incoming swarm.log diverges from existing relay swarm.log");
                }
                existing
            } else {
                if incoming.entries.get(..existing.entries.len()) != Some(existing.entries.as_slice()) {
                    bail!("incoming swarm.log does not strictly extend existing relay swarm.log");
                }
                write_private(&log_path, &swarm::serialize_log(&incoming.entries)?)?;
                incoming.clone()
            }
        } else {
            write_private(&log_path, &swarm::serialize_log(&incoming.entries)?)?;
            incoming.clone()
        };
        for legacy in ["allowed", "swarm.enabled"] {
            let _ = std::fs::remove_file(dir.join(legacy));
        }
        Ok(chosen)
    })
}

/// The relay's root certificate (DER), creating the certificates if needed.
pub fn root(dir: &Path, ip: IpAddr) -> Result<Vec<u8>> {
    ensure_dir(dir)?;
    tls_config(dir, ip)?;
    Ok(read_private(&dir.join("ca.der"))?.expect("tls_config wrote ca.der"))
}

fn ensure_dir(dir: &Path) -> Result<()> {
    crate::state::StateDir::open(dir).map(|_| ())
}

#[derive(Debug, Default)]
pub(crate) struct RelayAdmissions {
    connections: Mutex<Admissions>,
    revoked: Notify,
}

#[derive(Debug, Default)]
struct Admissions {
    active: HashMap<EndpointId, usize>,
    revoking: HashMap<EndpointId, usize>,
}

impl RelayAdmissions {
    pub(crate) fn revoke(&self, ids: impl IntoIterator<Item = EndpointId>) {
        let mut connections = self.connections.lock().expect("relay admissions lock");
        let mut changed = false;
        for id in ids {
            if let Some(count) = connections.active.remove(&id) {
                connections.revoking.insert(id, count);
                changed = true;
            }
        }
        if changed {
            self.revoked.notify_one();
        }
    }

    async fn evict(&self, clients: &Clients) {
        let mut pending = Vec::new();
        loop {
            pending.extend(
                self.connections.lock().expect("relay admissions lock").revoking.keys().copied(),
            );
            if pending.is_empty() {
                self.revoked.notified().await;
                continue;
            }
            // on_connect runs before iroh registers the transport. Repeat until every
            // admission has disconnected, including ones not yet visible to disconnect().
            for id in pending.drain(..) {
                clients.disconnect(id, None);
            }
            tokio::select! {
                _ = self.revoked.notified() => {}
                _ = tokio::time::sleep(Duration::from_millis(10)) => {}
            }
        }
    }
}

/// Admits only active members of the relay's verified `swarm.log`.
#[derive(Debug)]
struct Allowed {
    swarm: Arc<RelaySwarmStore>,
}

impl AccessControl for Allowed {
    async fn on_connect(&self, request: &ClientRequest) -> Access {
        let id = request.endpoint_id();
        let admissions = &self.swarm.relay_admissions.connections;
        match self.swarm.with_active_member(&id, || {
            let mut connections = admissions.lock().expect("relay admissions lock");
            *connections.active.entry(id).or_default() += 1;
        }).await {
            Ok(true) => Access::Allow,
            Ok(false) => {
                eprintln!("cterm-net relay: refused {id}");
                Access::Deny { reason: Some("not allowed".into()) }
            }
            Err(err) => {
                eprintln!("cterm-net relay: refused {id}: {err:#}");
                Access::Deny { reason: Some("not allowed".into()) }
            }
        }
    }

    fn on_disconnect(&self, id: EndpointId, _connection: ConnectionId) {
        use std::collections::hash_map::Entry;
        let mut connections = self.swarm.relay_admissions.connections.lock().expect("relay admissions lock");
        let Admissions { active, revoking } = &mut *connections;
        let mut entry = match revoking.entry(id) {
            Entry::Occupied(entry) => entry,
            Entry::Vacant(_) => match active.entry(id) {
                Entry::Occupied(entry) => entry,
                Entry::Vacant(_) => return,
            },
        };
        *entry.get_mut() -= 1;
        if *entry.get() == 0 {
            entry.remove();
        }
    }
}

#[cfg(test)]
pub(crate) fn server_tls_config(dir: &Path, ip: IpAddr) -> Result<rustls::ServerConfig> {
    tls_config(dir, ip)
}

/// The relay's TLS config: a root generated on first start, and a server certificate for `ip`
/// signed by it (kept apart: rustls will not take a self-signed server certificate as its own
/// root). Regenerates the server certificate when the IP changes.
fn tls_config(dir: &Path, ip: IpAddr) -> Result<rustls::ServerConfig> {
    let ca_path = dir.join("ca.der");
    let ca_key_path = dir.join("ca.key");
    let leaf_path = dir.join("leaf.der");
    let leaf_key_path = dir.join("leaf.key");
    let ip_path = dir.join("leaf.ip");

    let ca_key = match read_private(&ca_key_path)? {
        Some(der) => rcgen::KeyPair::try_from(der.as_slice()).context("ca.key")?,
        None => {
            let key = rcgen::KeyPair::generate()?;
            write_private(&ca_key_path, &key.serialize_der())?;
            let _ = std::fs::remove_file(&ca_path);
            key
        }
    };
    let mut ca_params = rcgen::CertificateParams::new(Vec::<String>::new())?;
    ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    ca_params.distinguished_name.push(rcgen::DnType::CommonName, "cterm relay root");
    ca_params.not_after = rcgen::date_time_ymd(2100, 1, 1);
    if read_private(&ca_path)?.is_none() {
        write_private(&ca_path, ca_params.self_signed(&ca_key)?.der())?;
        let _ = std::fs::remove_file(&leaf_path);
    }

    let current_ip = read_private(&ip_path)?.map(|b| String::from_utf8_lossy(&b).trim().to_string());
    if read_private(&leaf_path)?.is_none() || current_ip.as_deref() != Some(&ip.to_string()) {
        let issuer = rcgen::Issuer::new(ca_params, ca_key);
        let leaf_key = rcgen::KeyPair::generate()?;
        let mut leaf = rcgen::CertificateParams::new(Vec::<String>::new())?;
        leaf.subject_alt_names = vec![rcgen::SanType::IpAddress(ip)];
        leaf.not_after = rcgen::date_time_ymd(2100, 1, 1);
        write_private(&leaf_key_path, &leaf_key.serialize_der())?;
        write_private(&leaf_path, leaf.signed_by(&leaf_key, &issuer)?.der())?;
        write_private(&ip_path, ip.to_string().as_bytes())?;
    }

    let ca = CertificateDer::from(read_private(&ca_path)?.expect("ca.der"));
    let leaf = CertificateDer::from(read_private(&leaf_path)?.expect("leaf.der"));
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(read_private(&leaf_key_path)?.expect("leaf.key")));
    Ok(rustls::ServerConfig::builder_with_provider(iroh_relay::tls::default_provider())
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_no_client_auth()
        .with_single_cert(vec![leaf, ca], key)?)
}
