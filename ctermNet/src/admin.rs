//! In-band mesh admin RPCs (`cterm/admin/1` ALPN): query a remote host's build versions,
//! atomically install updated Linux `cterm-mux` / `cterm-net` binaries, and restart its daemons.
//! Restricted strictly to `Role::Admin` swarm members.

use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Stdio,
    sync::Arc,
    time::Duration,
};

use std::io::Write;

use anyhow::{Context, Result, anyhow, bail};
use iroh::{Endpoint, EndpointId, endpoint::{Connection, RecvStream, SendStream}};
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWriteExt},
    process::Command,
    sync::OnceCell,
    task::JoinSet,
};

use crate::{
    control::{ControlClient, LeaseConfig},
    dial::{self, DialError},
    endpoint::{self, ADMIN_ALPN, Relay},
    serve::{CLOSE_NOT_AUTHORIZED, SessionGate},
    state::StateDir,
    swarm::load_state_swarm,
};

/// Maximum binary size accepted by `install` (128 MiB).
const MAX_INSTALL_BYTES: u64 = 128 * 1024 * 1024;
/// Maximum JSON request/response header line length (64 KiB).
const MAX_HEADER_BYTES: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AdminTarget {
    Mux,
    Net,
}

impl AdminTarget {
    pub fn parse(s: &str) -> Result<Self> {
        match s {
            "mux" => Ok(Self::Mux),
            "net" => Ok(Self::Net),
            _ => bail!("expected target 'mux' or 'net', got '{s}'"),
        }
    }

    pub fn binary_name(self) -> &'static str {
        match self {
            Self::Mux => "cterm-mux",
            Self::Net => "cterm-net",
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum AdminRequest {
    Info,
    Install {
        target: AdminTarget,
        size: u64,
        blake3: String,
    },
    Restart {
        target: AdminTarget,
    },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdminInfo {
    pub os: String,
    pub arch: String,
    pub net_version: String,
    pub mux_version: Option<String>,
    pub can_upgrade: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct AdminResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    info: Option<AdminInfo>,
}

impl AdminResponse {
    fn ok() -> Self {
        Self { ok: true, error: None, info: None }
    }

    fn info(info: AdminInfo) -> Self {
        Self { ok: true, error: None, info: Some(info) }
    }

    fn err(msg: impl Into<String>) -> Self {
        Self { ok: false, error: Some(msg.into()), info: None }
    }
}

fn normalized_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "x86_64",
        "aarch64" => "arm64",
        other => other,
    }
}

/// Handles one incoming `ADMIN_ALPN` connection on `cterm-net serve`.
pub(crate) async fn serve_admin(
    state: &StateDir,
    gate: &SessionGate,
    lease: LeaseConfig,
    conn: Connection,
    mux_exe: &Path,
) -> Result<()> {
    let remote = conn.remote_id();
    let _guard = gate.register(remote, conn.clone());

    let (mut send, mut recv) =
        match tokio::time::timeout(Duration::from_secs(15), conn.accept_bi()).await {
            Ok(Ok(pair)) => pair,
            Ok(Err(err)) => return Err(err).context("waiting for admin stream"),
            Err(_) => {
                conn.close(CLOSE_NOT_AUTHORIZED.into(), b"admin stream open timed out");
                return Ok(());
            }
        };

    // Relay-ordered admission requiring Role::Admin.
    let local = match load_state_swarm(state) {
        Ok(Some(v)) => v,
        Ok(None) | Err(_) => {
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm state unavailable");
            return Ok(());
        }
    };
    let client = match ControlClient::from_swarm(state, &local) {
        Ok(c) => c,
        Err(_) => {
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"relay control unavailable");
            return Ok(());
        }
    };
    let (verified, sent_at) = match client
        .freshness_check(state, Some(remote), Duration::from_secs(10))
        .await
    {
        Ok(res) => res,
        Err(_) => {
            conn.close(CLOSE_NOT_AUTHORIZED.into(), b"swarm freshness check denied");
            return Ok(());
        }
    };
    if !gate.merge_and_admit(verified, remote, sent_at, lease.ttl) {
        eprintln!("cterm-net: refused admin RPC from {remote}: not an active swarm admin");
        conn.close(CLOSE_NOT_AUTHORIZED.into(), b"admin authorization required");
        return Ok(());
    }

    let req = match read_json_line::<AdminRequest>(&mut recv).await {
        Ok(req) => req,
        Err(err) => {
            let _ = write_response(&mut send, &AdminResponse::err(format!("invalid request: {err}"))).await;
            return Ok(());
        }
    };

    match req {
        AdminRequest::Info => {
            let info = gather_host_info(mux_exe).await;
            write_response(&mut send, &AdminResponse::info(info)).await?;
        }
        AdminRequest::Install { target, size, blake3 } => {
            if !cfg!(target_os = "linux") {
                write_response(
                    &mut send,
                    &AdminResponse::err("Remote binary upgrades are only supported on Linux hosts."),
                )
                .await?;
                return Ok(());
            }
            let bin_dir = match default_bin_dir() {
                Ok(dir) => dir,
                Err(err) => {
                    write_response(&mut send, &AdminResponse::err(err.to_string())).await?;
                    return Ok(());
                }
            };
            match install_binary_from_stream(&mut recv, &bin_dir, target, size, &blake3).await {
                Ok(()) => {
                    eprintln!("cterm-net: {remote} installed {}", target.binary_name());
                    write_response(&mut send, &AdminResponse::ok()).await?;
                }
                Err(err) => {
                    write_response(&mut send, &AdminResponse::err(format!("{err:#}"))).await?;
                }
            }
        }
        AdminRequest::Restart { target } => {
            if !cfg!(target_os = "linux") {
                write_response(
                    &mut send,
                    &AdminResponse::err("Remote server restart is only supported on Linux hosts."),
                )
                .await?;
                return Ok(());
            }
            match target {
                AdminTarget::Mux => match restart_linux_mux(mux_exe).await {
                    Ok(()) => {
                        eprintln!("cterm-net: {remote} restarted cterm-mux");
                        write_response(&mut send, &AdminResponse::ok()).await?;
                    }
                    Err(err) => {
                        write_response(&mut send, &AdminResponse::err(format!("{err:#}"))).await?;
                    }
                },
                AdminTarget::Net => {
                    eprintln!("cterm-net: {remote} requested cterm-net restart");
                    write_response(&mut send, &AdminResponse::ok()).await?;
                    // Allow the client to receive and acknowledge the response before systemd stops us.
                    tokio::time::sleep(Duration::from_millis(150)).await;
                    if let Err(err) = trigger_linux_net_restart().await {
                        eprintln!("cterm-net: restarting cterm-net.service failed: {err:#}");
                    }
                }
            }
        }
    }

    let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    Ok(())
}

async fn read_json_line<T: serde::de::DeserializeOwned>(recv: &mut RecvStream) -> Result<T> {
    let mut buf = Vec::with_capacity(256);
    let mut byte = [0u8; 1];
    loop {
        match tokio::time::timeout(Duration::from_secs(15), recv.read(&mut byte)).await {
            Ok(Ok(Some(1))) => {
                if byte[0] == b'\n' {
                    break;
                }
                if buf.len() >= MAX_HEADER_BYTES {
                    bail!("request header exceeds {MAX_HEADER_BYTES} bytes");
                }
                buf.push(byte[0]);
            }
            Ok(Ok(Some(_))) => unreachable!(),
            Ok(Ok(None)) => {
                if buf.is_empty() {
                    bail!("unexpected EOF before request header");
                }
                break;
            }
            Ok(Err(err)) => return Err(err.into()),
            Err(_) => bail!("timed out reading request header"),
        }
    }
    Ok(serde_json::from_slice(&buf)?)
}

async fn write_response(send: &mut SendStream, resp: &AdminResponse) -> Result<()> {
    let mut line = serde_json::to_vec(resp)?;
    line.push(b'\n');
    send.write_all(&line).await?;
    send.finish()?;
    Ok(())
}

async fn gather_host_info(mux_exe: &Path) -> AdminInfo {
    let mux_version = tokio::time::timeout(
        Duration::from_secs(5),
        Command::new(mux_exe)
            .arg("version")
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output(),
    )
    .await
    .ok()
    .and_then(|res| res.ok())
    .filter(|out| out.status.success())
    .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
    .filter(|s| !s.is_empty());

    AdminInfo {
        os: std::env::consts::OS.to_string(),
        arch: normalized_arch().to_string(),
        net_version: crate::build_version(),
        mux_version,
        can_upgrade: cfg!(target_os = "linux"),
    }
}

fn default_bin_dir() -> Result<PathBuf> {
    let home = std::env::var_os("HOME").ok_or_else(|| anyhow!("HOME is not set"))?;
    Ok(PathBuf::from(home).join(".local/bin"))
}

async fn install_binary_from_stream<R: AsyncRead + Unpin>(
    reader: &mut R,
    bin_dir: &Path,
    target: AdminTarget,
    size: u64,
    expected_blake3: &str,
) -> Result<()> {
    if size == 0 || size > MAX_INSTALL_BYTES {
        bail!("invalid binary size {size} (must be 1..={MAX_INSTALL_BYTES})");
    }
    let expected = blake3::Hash::from_hex(expected_blake3)
        .map_err(|_| anyhow!("invalid blake3 digest"))?;

    tokio::fs::create_dir_all(bin_dir)
        .await
        .with_context(|| format!("creating {}", bin_dir.display()))?;

    let mut nonce = [0u8; 8];
    getrandom::fill(&mut nonce).map_err(|err| anyhow!("random nonce: {err}"))?;
    let nonce_hex = data_encoding::HEXLOWER.encode(&nonce);
    let tmp_path = bin_dir.join(format!(
        ".{}.{}.{}",
        target.binary_name(),
        std::process::id(),
        nonce_hex
    ));
    let final_path = bin_dir.join(target.binary_name());

    let write_res: Result<()> = async {
        let mut file = tokio::fs::File::create(&tmp_path)
            .await
            .with_context(|| format!("creating {}", tmp_path.display()))?;
        let mut hasher = blake3::Hasher::new();
        let mut remaining = size;
        let mut buf = vec![0u8; 65536];
        while remaining > 0 {
            let want = (remaining as usize).min(buf.len());
            let n = tokio::time::timeout(Duration::from_secs(60), reader.read(&mut buf[..want]))
                .await
                .map_err(|_| anyhow!("timed out receiving binary payload"))??;
            if n == 0 {
                bail!("unexpected EOF after {} of {size} bytes", size - remaining);
            }
            hasher.update(&buf[..n]);
            file.write_all(&buf[..n]).await?;
            remaining -= n as u64;
        }
        file.flush().await?;
        file.sync_all().await?;
        drop(file);

        let actual = hasher.finalize();
        if actual != expected {
            bail!(
                "blake3 mismatch for {}: expected {}, got {}",
                target.binary_name(),
                expected.to_hex(),
                actual.to_hex()
            );
        }
        std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o700))
            .with_context(|| format!("chmod {}", tmp_path.display()))?;
        std::fs::rename(&tmp_path, &final_path).with_context(|| {
            format!("renaming {} to {}", tmp_path.display(), final_path.display())
        })?;
        Ok(())
    }
    .await;

    if write_res.is_err() {
        let _ = tokio::fs::remove_file(&tmp_path).await;
    }
    write_res
}

fn apply_xdg_runtime_dir(cmd: &mut Command) {
    if std::env::var_os("XDG_RUNTIME_DIR").is_some() {
        return;
    }
    let uid = unsafe { libc::geteuid() };
    let candidate = PathBuf::from(format!("/run/user/{uid}"));
    if candidate.is_dir() {
        cmd.env("XDG_RUNTIME_DIR", candidate);
    }
}

async fn restart_linux_mux(mux_exe: &Path) -> Result<()> {
    // If systemd manages cterm-mux.service, restart it there so the new binary stays supervised.
    let mut check = Command::new("systemctl");
    check
        .args(["--user", "is-active", "--quiet", "cterm-mux.service"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    apply_xdg_runtime_dir(&mut check);
    let managed = check.status().await.is_ok_and(|s| s.success());
    if managed {
        let mut restart = Command::new("systemctl");
        restart
            .args(["--user", "restart", "cterm-mux.service"])
            .stdin(Stdio::null());
        apply_xdg_runtime_dir(&mut restart);
        let out = restart.output().await.context("running systemctl --user restart cterm-mux.service")?;
        if !out.status.success() {
            let detail = String::from_utf8_lossy(&out.stderr).trim().to_string();
            bail!("systemctl --user restart cterm-mux.service failed: {detail}");
        }
        return Ok(());
    }

    let mut stop = Command::new(mux_exe);
    stop.arg("stop").stdin(Stdio::null());
    apply_xdg_runtime_dir(&mut stop);
    let out = stop.output().await.with_context(|| format!("running {} stop", mux_exe.display()))?;
    if !out.status.success() {
        let detail = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!("cterm-mux stop failed: {detail}");
    }
    Ok(())
}

async fn trigger_linux_net_restart() -> Result<()> {
    let mut restart = Command::new("systemctl");
    restart
        .args(["--user", "restart", "--no-block", "cterm-net.service"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    apply_xdg_runtime_dir(&mut restart);
    let out = restart
        .output()
        .await
        .context("running systemctl --user restart --no-block cterm-net.service")?;
    if !out.status.success() {
        let detail = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!("systemctl --user restart cterm-net.service failed: {detail}");
    }
    Ok(())
}

// MARK: - Client RPCs

async fn send_admin_request(
    state: Arc<StateDir>,
    host: EndpointId,
    req: &AdminRequest,
    payload_file: Option<&Path>,
    timeout: Duration,
    fallback_endpoint: Option<&OnceCell<Endpoint>>,
) -> Result<AdminResponse, DialError> {
    let mut header = serde_json::to_vec(req)
        .map_err(|err| DialError::Unreachable(format!("encoding admin request: {err}")))?;
    header.push(b'\n');

    let response_bytes = if let Some(res) =
        dial::exchange_via_proxy(&state, host, ADMIN_ALPN, timeout, &header, payload_file).await
    {
        res?
    } else if let Some(cell) = fallback_endpoint {
        let ep = cell
            .get_or_try_init(|| async {
                endpoint::bind(&state, &[], Relay::Configured)
                    .await
                    .map_err(DialError::from)
            })
            .await?
            .clone();
        let stream = dial::connect_alpn_on_endpoint(ep, state, host, timeout, ADMIN_ALPN).await?;
        exchange_on_stream(stream, &header, payload_file, timeout, false).await?
    } else {
        let stream = dial::connect_alpn(state, host, timeout, ADMIN_ALPN).await?;
        exchange_on_stream(stream, &header, payload_file, timeout, true).await?
    };

    serde_json::from_slice::<AdminResponse>(&response_bytes).map_err(|err| {
        DialError::Unreachable(format!(
            "invalid admin response from {host}: {err} (raw: {})",
            String::from_utf8_lossy(&response_bytes).trim()
        ))
    })
}

async fn exchange_on_stream(
    stream: dial::MuxStream,
    header: &[u8],
    payload_file: Option<&Path>,
    timeout: Duration,
    close_endpoint: bool,
) -> Result<Vec<u8>, DialError> {
    let dial::MuxStream { endpoint, conn, mut send, mut recv, _lease, .. } = stream;
    send.write_all(header)
        .await
        .map_err(|err| DialError::Unreachable(format!("writing admin request: {err}")))?;
    if let Some(path) = payload_file {
        let mut file = tokio::fs::File::open(path).await.map_err(|err| {
            DialError::Unreachable(format!("opening {}: {err}", path.display()))
        })?;
        tokio::io::copy(&mut file, &mut send)
            .await
            .map_err(|err| DialError::Unreachable(format!("streaming binary: {err}")))?;
    }
    send.finish()
        .map_err(|err| DialError::Unreachable(format!("finishing admin request: {err}")))?;

    let resp = tokio::time::timeout(timeout, recv.read_to_end(1024 * 1024))
        .await
        .map_err(|_| DialError::Unreachable("timed out waiting for admin response".into()))?
        .map_err(|err| DialError::Unreachable(format!("reading admin response: {err}")))?;
    conn.close(0u32.into(), b"");
    if close_endpoint {
        endpoint.close().await;
    }
    drop(_lease);
    Ok(resp)
}

async fn peer_info_impl(
    state: Arc<StateDir>,
    host: EndpointId,
    timeout: Duration,
    fallback_endpoint: Option<&OnceCell<Endpoint>>,
) -> Result<AdminInfo, DialError> {
    let resp = send_admin_request(state, host, &AdminRequest::Info, None, timeout, fallback_endpoint).await?;
    if !resp.ok {
        return Err(DialError::Unreachable(
            resp.error.unwrap_or_else(|| "remote info failed".into()),
        ));
    }
    resp.info
        .ok_or_else(|| DialError::Unreachable("remote info response missing info payload".into()))
}

pub async fn peer_info(
    state: Arc<StateDir>,
    host: EndpointId,
    timeout: Duration,
) -> Result<AdminInfo, DialError> {
    peer_info_impl(state, host, timeout, None).await
}

#[derive(Serialize)]
struct PeerInfoBatchItem {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    info: Option<AdminInfo>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

/// Probes multiple peers concurrently without opening competing relay connections for this
/// machine's `EndpointId`: uses the local `cterm-net serve` dial proxy when available, or
/// binds a single shared `Endpoint` across all probes. Streams one NDJSON line per peer.
pub async fn peer_info_batch(
    state: Arc<StateDir>,
    hosts: &[EndpointId],
    timeout: Duration,
) -> Result<()> {
    if hosts.is_empty() {
        return Ok(());
    }
    let fallback_endpoint = Arc::new(OnceCell::new());

    let mut set = JoinSet::new();
    for &host in hosts {
        let state = state.clone();
        let fallback = fallback_endpoint.clone();
        set.spawn(async move {
            let res = peer_info_impl(state, host, timeout, Some(fallback.as_ref())).await;
            (host, res)
        });
    }

    while let Some(joined) = set.join_next().await {
        let (host, res) = joined.context("peer-info-batch task panicked")?;
        let item = match res {
            Ok(info) => PeerInfoBatchItem {
                id: host.to_string(),
                info: Some(info),
                error: None,
            },
            Err(err) => PeerInfoBatchItem {
                id: host.to_string(),
                info: None,
                error: Some(err.to_string()),
            },
        };
        println!("{}", serde_json::to_string(&item)?);
        let _ = std::io::stdout().flush();
    }

    if let Some(ep) = fallback_endpoint.get() {
        ep.close().await;
    }
    Ok(())
}

pub async fn peer_install(
    state: Arc<StateDir>,
    host: EndpointId,
    target: AdminTarget,
    local_path: &Path,
    timeout: Duration,
) -> Result<(), DialError> {
    let meta = std::fs::metadata(local_path).map_err(|err| {
        DialError::Unreachable(format!("reading {}: {err}", local_path.display()))
    })?;
    let size = meta.len();
    if size == 0 || size > MAX_INSTALL_BYTES {
        return Err(DialError::Unreachable(format!(
            "invalid binary size {size} for {}",
            local_path.display()
        )));
    }
    let mut file = std::fs::File::open(local_path).map_err(|err| {
        DialError::Unreachable(format!("opening {}: {err}", local_path.display()))
    })?;
    let mut hasher = blake3::Hasher::new();
    std::io::copy(&mut file, &mut hasher).map_err(|err| {
        DialError::Unreachable(format!("hashing {}: {err}", local_path.display()))
    })?;
    let digest = hasher.finalize().to_hex().to_string();

    let req = AdminRequest::Install { target, size, blake3: digest };
    let resp = send_admin_request(state, host, &req, Some(local_path), timeout, None).await?;
    if !resp.ok {
        return Err(DialError::Unreachable(
            resp.error.unwrap_or_else(|| "remote install failed".into()),
        ));
    }
    Ok(())
}

pub async fn peer_restart(
    state: Arc<StateDir>,
    host: EndpointId,
    target: AdminTarget,
    timeout: Duration,
) -> Result<(), DialError> {
    let req = AdminRequest::Restart { target };
    let resp = send_admin_request(state, host, &req, None, timeout, None).await?;
    if !resp.ok {
        return Err(DialError::Unreachable(
            resp.error.unwrap_or_else(|| "remote restart failed".into()),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn install_binary_from_stream_verifies_hash_and_replaces_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let payload = b"#!/bin/sh\necho new-binary\n";
        let hash = blake3::hash(payload).to_hex().to_string();

        // Pre-existing binary should be atomically replaced.
        std::fs::write(dir.path().join("cterm-mux"), b"old").unwrap();

        let mut cursor = std::io::Cursor::new(payload.as_slice());
        install_binary_from_stream(&mut cursor, dir.path(), AdminTarget::Mux, payload.len() as u64, &hash)
            .await
            .unwrap();

        let installed = std::fs::read(dir.path().join("cterm-mux")).unwrap();
        assert_eq!(installed, payload);
        let mode = std::fs::metadata(dir.path().join("cterm-mux")).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700);
    }

    #[tokio::test]
    async fn install_binary_from_stream_rejects_bad_hash_and_keeps_old_file() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("cterm-net"), b"keep-me").unwrap();

        let payload = b"corrupted";
        let wrong_hash = blake3::hash(b"expected").to_hex().to_string();
        let mut cursor = std::io::Cursor::new(payload.as_slice());
        let err = install_binary_from_stream(
            &mut cursor,
            dir.path(),
            AdminTarget::Net,
            payload.len() as u64,
            &wrong_hash,
        )
        .await
        .unwrap_err();
        assert!(err.to_string().contains("blake3 mismatch"), "got: {err}");
        assert_eq!(std::fs::read(dir.path().join("cterm-net")).unwrap(), b"keep-me");
        // No temp files left behind.
        let entries: Vec<_> = std::fs::read_dir(dir.path()).unwrap().collect();
        assert_eq!(entries.len(), 1);
    }
}
