//! Pinned TLS 1.3 HTTPS control plane (`relay_port + 1`) for swarm commit, paginated catch-up,
//! nonced freshness checks, and full-duplex NDJSON watch/heartbeat streaming.

use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::{BASE64URL_NOPAD, HEXLOWER};
use iroh::{EndpointId, RelayUrl, SecretKey};
use rustls_pki_types::{CertificateDer, ServerName};
use serde::{Deserialize, Serialize};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader},
    net::TcpStream,
    task::JoinHandle,
};
use tokio_rustls::TlsConnector;

use crate::{
    state::StateDir,
    swarm::{
        self, SignedEntry, VerifiedSwarm, load_state_swarm, save_state_swarm_monotonic,
        verify_next_entry,
    },
};

/// TCP port offset from the iroh relay port (`40000` -> `40001`).
pub const CONTROL_PORT_OFFSET: u16 = 1;

const MAX_HTTP_HEAD_BYTES: usize = 16 * 1024;
const MAX_HTTP_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_WATCH_LINE_BYTES: usize = 512 * 1024;
#[cfg(feature = "relay")]
const DEFAULT_BATCH_BYTE_BUDGET: usize = 2 * 1024 * 1024;
const AUTH_SIGN_DOMAIN: &[u8] = b"cterm-relay-auth-v1\0";
const WATCH_UPGRADE_PROTO: &str = "cterm-watch-v1";

#[derive(Debug, Clone, Copy)]
pub struct LeaseConfig {
    pub ttl: Duration,
    pub heartbeat: Duration,
}

impl Default for LeaseConfig {
    fn default() -> Self {
        Self { ttl: Duration::from_secs(30), heartbeat: Duration::from_secs(10) }
    }
}

#[derive(Debug)]
pub enum ControlError {
    Revoked(String),
    PeerRevoked(EndpointId),
    Conflict { epoch: u64, tip_hash: String },
    Transport(anyhow::Error),
}

impl std::fmt::Display for ControlError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Revoked(msg) => write!(f, "revoked: {msg}"),
            Self::PeerRevoked(id) => write!(f, "peer {id} is not an active swarm member"),
            Self::Conflict { epoch, .. } => write!(f, "commit conflict at epoch {epoch}"),
            Self::Transport(err) => write!(f, "{err:#}"),
        }
    }
}

impl std::error::Error for ControlError {}

impl From<anyhow::Error> for ControlError {
    fn from(err: anyhow::Error) -> Self {
        Self::Transport(err)
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct ChallengeReq {
    id: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct ChallengeResp {
    challenge: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct CommitResp {
    epoch: u64,
    tip_hash: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct LogResp {
    epoch: u64,
    tip_hash: String,
    entries: Vec<SignedEntry>,
    has_more: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct FreshnessReq {
    nonce: String,
    since_epoch: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct FreshnessResp {
    nonce: String,
    epoch: u64,
    tip_hash: String,
    entries: Vec<SignedEntry>,
    has_more: bool,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum WatchClientMsg {
    Ping { nonce: String },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum WatchServerMsg {
    Entry { entry: SignedEntry },
    Pong { nonce: String, epoch: u64, tip_hash: String },
}

fn auth_sign_message(challenge: &[u8], method: &str, path_and_query: &str, body: &[u8]) -> Vec<u8> {
    let body_hash = blake3::hash(body);
    let mut msg = Vec::with_capacity(
        AUTH_SIGN_DOMAIN.len() + challenge.len() + method.len() + 1 + path_and_query.len() + 1 + 32,
    );
    msg.extend_from_slice(AUTH_SIGN_DOMAIN);
    msg.extend_from_slice(challenge);
    msg.extend_from_slice(method.as_bytes());
    msg.push(0);
    msg.extend_from_slice(path_and_query.as_bytes());
    msg.push(0);
    msg.extend_from_slice(body_hash.as_bytes());
    msg
}

fn random_hex(len: usize) -> Result<String> {
    let mut buf = vec![0u8; len];
    getrandom::fill(&mut buf).map_err(|err| anyhow!("getrandom: {err}"))?;
    Ok(HEXLOWER.encode(&buf))
}

fn control_endpoint_from_relay(url: &RelayUrl) -> Result<(String, u16, ServerName<'static>)> {
    let host = url.host_str().ok_or_else(|| anyhow!("relay URL has no host"))?.to_string();
    let base_port = url.port_or_known_default().unwrap_or(443);
    let port = base_port
        .checked_add(CONTROL_PORT_OFFSET)
        .ok_or_else(|| anyhow!("relay control port overflow"))?;
    let trimmed = host.trim_start_matches('[').trim_end_matches(']');
    let server_name = ServerName::try_from(trimmed.to_string())
        .map_err(|_| anyhow!("invalid relay host for TLS SNI: {host}"))?;
    Ok((trimmed.to_string(), port, server_name))
}

fn build_client_tls(ca_der: &[u8]) -> Result<Arc<rustls::ClientConfig>> {
    let mut roots = rustls::RootCertStore::empty();
    roots
        .add(CertificateDer::from(ca_der.to_vec()))
        .context("adding pinned relay CA")?;
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let cfg = rustls::ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .context("TLS 1.3 client config")?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(Arc::new(cfg))
}

// ---------------------------------------------------------------------------
// Minimal HTTP/1.1 framing using `httparse`
// ---------------------------------------------------------------------------

async fn read_head_bytes<R: AsyncRead + Unpin>(reader: &mut R) -> Result<(Vec<u8>, Vec<u8>)> {
    let mut buf = Vec::with_capacity(1024);
    let mut chunk = [0u8; 1024];
    loop {
        if let Some(pos) = find_header_end(&buf) {
            let leftover = buf.split_off(pos);
            return Ok((buf, leftover));
        }
        if buf.len() >= MAX_HTTP_HEAD_BYTES {
            bail!("HTTP header exceeds {MAX_HTTP_HEAD_BYTES} bytes");
        }
        let n = reader.read(&mut chunk).await?;
        if n == 0 {
            bail!("unexpected EOF reading HTTP headers");
        }
        buf.extend_from_slice(&chunk[..n]);
    }
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4)
}

async fn read_exact_body<R: AsyncRead + Unpin>(
    reader: &mut R,
    leftover: Vec<u8>,
    content_length: usize,
) -> Result<Vec<u8>> {
    if content_length > MAX_HTTP_BODY_BYTES {
        bail!("HTTP body exceeds {MAX_HTTP_BODY_BYTES} bytes");
    }
    let mut body = Vec::with_capacity(content_length);
    let take = leftover.len().min(content_length);
    body.extend_from_slice(&leftover[..take]);
    if body.len() < content_length {
        let remaining = content_length - body.len();
        let start = body.len();
        body.resize(content_length, 0);
        reader.read_exact(&mut body[start..start + remaining]).await?;
    }
    Ok(body)
}

struct ParsedResponse {
    status: u16,
    body: Vec<u8>,
    leftover: Vec<u8>,
}

async fn read_http_response<R: AsyncRead + Unpin>(reader: &mut R) -> Result<ParsedResponse> {
    let (head, leftover) = read_head_bytes(reader).await?;
    let mut header_slots = [httparse::EMPTY_HEADER; 32];
    let mut resp = httparse::Response::new(&mut header_slots);
    match resp.parse(&head).context("parsing HTTP response")? {
        httparse::Status::Complete(_) => {}
        httparse::Status::Partial => bail!("incomplete HTTP response headers"),
    }
    let status = resp.code.ok_or_else(|| anyhow!("missing HTTP status code"))?;
    let mut content_length = 0usize;
    for h in resp.headers.iter() {
        if h.name.eq_ignore_ascii_case("content-length") {
            content_length = String::from_utf8_lossy(h.value)
                .trim()
                .parse()
                .context("invalid Content-Length")?;
        }
    }
    if status == 101 {
        return Ok(ParsedResponse { status, body: Vec::new(), leftover });
    }
    let body = read_exact_body(reader, leftover, content_length).await?;
    Ok(ParsedResponse { status, body, leftover: Vec::new() })
}

/// Cancel-safe NDJSON line reader: preserves partial bytes in `buf` if the future is dropped
/// mid-frame by `tokio::select!`.
async fn read_watch_line<R: AsyncBufReadExt + Unpin>(
    reader: &mut R,
    buf: &mut Vec<u8>,
) -> Result<Option<String>> {
    loop {
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            let line_bytes: Vec<u8> = buf.drain(..=pos).collect();
            let line = std::str::from_utf8(&line_bytes).context("watch line is not UTF-8")?;
            return Ok(Some(line.trim().to_string()));
        }
        if buf.len() >= MAX_WATCH_LINE_BYTES {
            bail!("watch NDJSON line exceeds {MAX_WATCH_LINE_BYTES} bytes");
        }
        let avail = reader.fill_buf().await?;
        if avail.is_empty() {
            if buf.is_empty() {
                return Ok(None);
            }
            let line_bytes = std::mem::take(buf);
            let line = std::str::from_utf8(&line_bytes).context("watch line is not UTF-8")?;
            return Ok(Some(line.trim().to_string()));
        }
        let remaining_cap = MAX_WATCH_LINE_BYTES - buf.len();
        if let Some(nl) = avail.iter().position(|&b| b == b'\n') {
            if nl > remaining_cap {
                bail!("watch NDJSON line exceeds {MAX_WATCH_LINE_BYTES} bytes");
            }
            buf.extend_from_slice(&avail[..=nl]);
            reader.consume(nl + 1);
        } else {
            let avail_len = avail.len();
            let take = avail_len.min(remaining_cap);
            buf.extend_from_slice(&avail[..take]);
            reader.consume(take);
            if take < avail_len {
                bail!("watch NDJSON line exceeds {MAX_WATCH_LINE_BYTES} bytes");
            }
        }
    }
}

fn remaining_timeout(deadline: Instant, what: &str) -> Result<Duration, ControlError> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|d| !d.is_zero())
        .ok_or_else(|| ControlError::Transport(anyhow!("{what} timed out")))
}

// ---------------------------------------------------------------------------
// Control Client
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub struct ControlClient {
    host: String,
    port: u16,
    server_name: ServerName<'static>,
    tls: Arc<rustls::ClientConfig>,
    key: SecretKey,
}

impl ControlClient {
    pub fn from_state(state: &StateDir) -> Result<Self> {
        let url = state.relay()?.ok_or_else(|| anyhow!("no relay configured"))?;
        let ca = state.relay_ca()?.ok_or_else(|| anyhow!("relay-ca.der is missing"))?;
        let key = state.node_key()?;
        Self::new(&url, &ca, key)
    }

    pub fn from_swarm(state: &StateDir, verified: &VerifiedSwarm) -> Result<Self> {
        let ca = verified.relay.ca_der()?;
        let key = state.node_key()?;
        Self::new(&verified.relay.url, &ca, key)
    }

    pub fn new(url: &RelayUrl, ca_der: &[u8], key: SecretKey) -> Result<Self> {
        let (host, port, server_name) = control_endpoint_from_relay(url)?;
        let tls = build_client_tls(ca_der)?;
        Ok(Self { host, port, server_name, tls, key })
    }

    async fn connect_tls_by(
        &self,
        deadline: Instant,
    ) -> Result<tokio_rustls::client::TlsStream<TcpStream>, ControlError> {
        let tcp_rem = remaining_timeout(deadline, "relay control connect")?;
        let tcp = tokio::time::timeout(tcp_rem, TcpStream::connect((self.host.as_str(), self.port)))
            .await
            .map_err(|_| {
                ControlError::Transport(anyhow!(
                    "relay control {}:{} timed out",
                    self.host,
                    self.port
                ))
            })?
            .with_context(|| format!("connecting to relay control {}:{}", self.host, self.port))?;
        let _ = tcp.set_nodelay(true);
        let tls_rem = remaining_timeout(deadline, "relay control TLS handshake")?;
        let connector = TlsConnector::from(self.tls.clone());
        let tls = tokio::time::timeout(tls_rem, connector.connect(self.server_name.clone(), tcp))
            .await
            .map_err(|_| ControlError::Transport(anyhow!("relay control TLS handshake timed out")))?
            .context("relay control TLS handshake")?;
        Ok(tls)
    }

    async fn fetch_challenge_by(&self, deadline: Instant) -> Result<Vec<u8>, ControlError> {
        let mut tls = self.connect_tls_by(deadline).await?;
        let req_body = serde_json::to_vec(&ChallengeReq { id: self.key.public().to_string() })
            .context("serializing challenge request")?;
        let req = format!(
            "POST /v1/auth/challenge HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            self.host,
            self.port,
            req_body.len()
        );
        let rem = remaining_timeout(deadline, "challenge request")?;
        tokio::time::timeout(rem, async {
            tls.write_all(req.as_bytes()).await?;
            tls.write_all(&req_body).await?;
            tls.flush().await?;
            read_http_response(&mut tls).await
        })
        .await
        .map_err(|_| ControlError::Transport(anyhow!("challenge request timed out")))?
        .map_err(ControlError::Transport)
        .and_then(|resp| match resp.status {
            200 => {
                let parsed: ChallengeResp = serde_json::from_slice(&resp.body)
                    .context("parsing challenge response")?;
                let bytes = HEXLOWER
                    .decode(parsed.challenge.as_bytes())
                    .context("decoding challenge hex")?;
                Ok(bytes)
            }
            403 => Err(ControlError::Revoked(
                String::from_utf8_lossy(&resp.body).trim().to_string(),
            )),
            code => Err(ControlError::Transport(anyhow!(
                "challenge failed with HTTP {code}: {}",
                String::from_utf8_lossy(&resp.body).trim()
            ))),
        })
    }

    async fn authed_request_by(
        &self,
        method: &str,
        path_and_query: &str,
        body: &[u8],
        deadline: Instant,
        before_send: impl FnOnce() -> Result<()>,
    ) -> Result<(u16, Vec<u8>), ControlError> {
        let challenge = self.fetch_challenge_by(deadline).await?;
        let sig = self
            .key
            .sign(&auth_sign_message(&challenge, method, path_and_query, body));
        let mut tls = self.connect_tls_by(deadline).await?;
        let req = format!(
            "{method} {path_and_query} HTTP/1.1\r\nHost: {}:{}\r\nX-Cterm-Id: {}\r\nX-Cterm-Challenge: {}\r\nX-Cterm-Sig: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            self.host,
            self.port,
            self.key.public(),
            HEXLOWER.encode(&challenge),
            BASE64URL_NOPAD.encode(&sig.to_bytes()),
            body.len()
        );
        let rem = remaining_timeout(deadline, path_and_query)?;
        let resp = tokio::time::timeout(rem, async {
            before_send()?;
            tls.write_all(req.as_bytes()).await?;
            if !body.is_empty() {
                tls.write_all(body).await?;
            }
            tls.flush().await?;
            read_http_response(&mut tls).await
        })
        .await
        .map_err(|_| ControlError::Transport(anyhow!("{method} {path_and_query} timed out")))?
        .map_err(ControlError::Transport)?;
        if resp.status == 403 {
            return Err(ControlError::Revoked(
                String::from_utf8_lossy(&resp.body).trim().to_string(),
            ));
        }
        Ok((resp.status, resp.body))
    }

    /// Shared paginated catch-up helper used by `freshness_check`, `pull`, and `409` rebase.
    /// Enforces a single end-to-end deadline and advances `(target_epoch, target_tip_hash)`
    /// monotonically if concurrent commits land on the relay between pages.
    pub async fn catch_up_to(
        &self,
        state: &StateDir,
        initial_entries: Vec<SignedEntry>,
        target_epoch: u64,
        target_tip_hash: &str,
        has_more: bool,
        timeout: Duration,
    ) -> Result<VerifiedSwarm, ControlError> {
        let local = load_state_swarm(state)?
            .ok_or_else(|| anyhow!("swarm mode is not enabled on this machine"))?;
        self.catch_up_from(
            state,
            local,
            initial_entries,
            target_epoch,
            target_tip_hash,
            has_more,
            Instant::now() + timeout,
        )
        .await
    }

    async fn catch_up_from(
        &self,
        state: &StateDir,
        mut local: VerifiedSwarm,
        initial_entries: Vec<SignedEntry>,
        mut target_epoch: u64,
        target_tip_hash: &str,
        mut has_more: bool,
        deadline: Instant,
    ) -> Result<VerifiedSwarm, ControlError> {
        let start_epoch = local.epoch;
        let mut target_tip_hash = target_tip_hash.to_string();

        apply_entries_in_place(&mut local, &initial_entries)?;

        while has_more || local.epoch < target_epoch {
            let path = format!("/v1/swarm/log?since={}", local.epoch);
            let (status, body) = self.authed_request_by("GET", &path, b"", deadline, || Ok(())).await?;
            if status != 200 {
                return Err(ControlError::Transport(anyhow!(
                    "GET {path} returned HTTP {status}: {}",
                    String::from_utf8_lossy(&body).trim()
                )));
            }
            let resp: LogResp = serde_json::from_slice(&body).context("parsing log response")?;
            if resp.epoch < target_epoch {
                return Err(ControlError::Transport(anyhow!(
                    "relay rolled back epoch from {target_epoch} to {}",
                    resp.epoch
                )));
            }
            target_epoch = resp.epoch;
            target_tip_hash = resp.tip_hash;

            let before = local.epoch;
            apply_entries_in_place(&mut local, &resp.entries)?;
            has_more = resp.has_more;
            if local.epoch == before && (has_more || local.epoch < target_epoch) {
                return Err(ControlError::Transport(anyhow!(
                    "relay log pagination made no progress at epoch {}",
                    local.epoch
                )));
            }
        }

        if local.epoch > target_epoch {
            return Err(ControlError::Transport(anyhow!(
                "relay reported stale epoch {target_epoch} < local epoch {}",
                local.epoch
            )));
        }
        if local.tip_hash_hex() != target_tip_hash {
            return Err(ControlError::Transport(anyhow!(
                "relay tip_hash mismatch at epoch {}",
                local.epoch
            )));
        }

        // Fast path: unchanged epoch needs no lock or disk re-verification.
        if local.epoch == start_epoch {
            return Ok(local);
        }
        let persisted = save_state_swarm_monotonic(state, &local)?;
        Ok(persisted)
    }

    pub async fn pull(
        &self,
        state: &StateDir,
        timeout: Duration,
    ) -> Result<VerifiedSwarm, ControlError> {
        let deadline = Instant::now() + timeout;
        let local = load_state_swarm(state)?
            .ok_or_else(|| anyhow!("swarm mode is not enabled on this machine"))?;
        let path = format!("/v1/swarm/log?since={}", local.epoch);
        let (status, body) = self.authed_request_by("GET", &path, b"", deadline, || Ok(())).await?;
        if status != 200 {
            return Err(ControlError::Transport(anyhow!(
                "GET {path} returned HTTP {status}: {}",
                String::from_utf8_lossy(&body).trim()
            )));
        }
        let resp: LogResp = serde_json::from_slice(&body).context("parsing log response")?;
        self.catch_up_from(state, local, resp.entries, resp.epoch, &resp.tip_hash, resp.has_more, deadline)
            .await
    }

    /// Synchronous nonced freshness check returning `(verified, sent_at)` where `sent_at` is
    /// captured immediately before transmitting the request.
    pub async fn freshness_check(
        &self,
        state: &StateDir,
        remote: Option<EndpointId>,
        timeout: Duration,
    ) -> Result<(VerifiedSwarm, Instant), ControlError> {
        let deadline = Instant::now() + timeout;
        let local = load_state_swarm(state)?
            .ok_or_else(|| anyhow!("swarm mode is not enabled on this machine"))?;
        let nonce = random_hex(16)?;
        let req_body = serde_json::to_vec(&FreshnessReq {
            nonce: nonce.clone(),
            since_epoch: local.epoch,
        })
        .context("serializing freshness request")?;

        let sent_at = Instant::now();
        let (status, body) = self
            .authed_request_by("POST", "/v1/swarm/freshness", &req_body, deadline, || Ok(()))
            .await?;
        if status != 200 {
            return Err(ControlError::Transport(anyhow!(
                "POST /v1/swarm/freshness returned HTTP {status}: {}",
                String::from_utf8_lossy(&body).trim()
            )));
        }
        let resp: FreshnessResp =
            serde_json::from_slice(&body).context("parsing freshness response")?;
        if resp.nonce != nonce {
            return Err(ControlError::Transport(anyhow!("relay freshness nonce mismatch")));
        }

        let verified = self
            .catch_up_from(state, local, resp.entries, resp.epoch, &resp.tip_hash, resp.has_more, deadline)
            .await?;

        let self_id = state.node_key()?.public();
        if !verified.is_member(&self_id) {
            return Err(ControlError::Revoked("this device was removed from the swarm".into()));
        }
        if let Some(peer) = remote
            && !verified.is_member(&peer)
        {
            return Err(ControlError::PeerRevoked(peer));
        }
        Ok((verified, sent_at))
    }

    /// Submits a signed candidate entry; on `409 Conflict`, catches up via paginated `pull` and
    /// retries with `build` re-evaluated on the new tip.
    pub async fn commit_with_rebase(
        &self,
        state: &StateDir,
        timeout: Duration,
        build: impl FnMut(&VerifiedSwarm) -> Result<Option<SignedEntry>>,
    ) -> Result<VerifiedSwarm, ControlError> {
        self.commit_with_rebase_guarded(state, timeout, build, |_| Ok(()))
            .await
    }

    /// Give the caller the candidate's parent at the last cancellable point, after challenge
    /// and TLS setup and before the first request byte, including on every rebased attempt.
    pub async fn commit_with_rebase_guarded(
        &self,
        state: &StateDir,
        timeout: Duration,
        mut build: impl FnMut(&VerifiedSwarm) -> Result<Option<SignedEntry>>,
        mut before_submit: impl FnMut(&VerifiedSwarm) -> Result<()>,
    ) -> Result<VerifiedSwarm, ControlError> {
        let deadline = Instant::now() + timeout;
        for _ in 0..16 {
            let local = load_state_swarm(state)?
                .ok_or_else(|| anyhow!("swarm mode is not enabled on this machine"))?;
            let Some(entry) = build(&local)? else {
                return Ok(local);
            };
            let body = serde_json::to_vec(&entry).context("serializing commit entry")?;
            let (status, resp_body) = self
                .authed_request_by("POST", "/v1/swarm/commit", &body, deadline, || before_submit(&local))
                .await?;
            match status {
                200 => {
                    let resp: CommitResp = serde_json::from_slice(&resp_body)
                        .context("parsing commit response")?;
                    let next = verify_next_entry(&local, &entry)?;
                    if next.epoch != resp.epoch || next.tip_hash_hex() != resp.tip_hash {
                        return Err(ControlError::Transport(anyhow!(
                            "commit response mismatch: expected epoch {}, got {}",
                            next.epoch,
                            resp.epoch
                        )));
                    }
                    let persisted = save_state_swarm_monotonic(state, &next)?;
                    return Ok(persisted);
                }
                409 => {
                    let _conflict: CommitResp = serde_json::from_slice(&resp_body)
                        .context("parsing 409 conflict response")?;
                    let rem = remaining_timeout(deadline, "commit rebase pull")?;
                    let _ = self.pull(state, rem).await?;
                }
                code => {
                    return Err(ControlError::Transport(anyhow!(
                        "POST /v1/swarm/commit returned HTTP {code}: {}",
                        String::from_utf8_lossy(&resp_body).trim()
                    )));
                }
            }
        }
        Err(ControlError::Transport(anyhow!("commit exceeded max conflict retries")))
    }

    async fn open_watch(
        &self,
        since: u64,
        timeout: Duration,
    ) -> Result<(tokio_rustls::client::TlsStream<TcpStream>, Vec<u8>), ControlError> {
        let deadline = Instant::now() + timeout;
        let path_and_query = format!("/v1/swarm/watch?since={since}");
        let challenge = self.fetch_challenge_by(deadline).await?;
        let sig = self
            .key
            .sign(&auth_sign_message(&challenge, "GET", &path_and_query, b""));
        let mut tls = self.connect_tls_by(deadline).await?;
        let req = format!(
            "GET {path_and_query} HTTP/1.1\r\nHost: {}:{}\r\nConnection: Upgrade\r\nUpgrade: {WATCH_UPGRADE_PROTO}\r\nX-Cterm-Id: {}\r\nX-Cterm-Challenge: {}\r\nX-Cterm-Sig: {}\r\n\r\n",
            self.host,
            self.port,
            self.key.public(),
            HEXLOWER.encode(&challenge),
            BASE64URL_NOPAD.encode(&sig.to_bytes()),
        );
        let rem = remaining_timeout(deadline, "watch upgrade")?;
        let resp = tokio::time::timeout(rem, async {
            tls.write_all(req.as_bytes()).await?;
            tls.flush().await?;
            read_http_response(&mut tls).await
        })
        .await
        .map_err(|_| ControlError::Transport(anyhow!("watch upgrade timed out")))?
        .map_err(ControlError::Transport)?;
        match resp.status {
            101 => Ok((tls, resp.leftover)),
            403 => Err(ControlError::Revoked(
                String::from_utf8_lossy(&resp.body).trim().to_string(),
            )),
            code => Err(ControlError::Transport(anyhow!(
                "watch upgrade failed with HTTP {code}: {}",
                String::from_utf8_lossy(&resp.body).trim()
            ))),
        }
    }
}

fn apply_entries_in_place(local: &mut VerifiedSwarm, entries: &[SignedEntry]) -> Result<()> {
    for entry in entries {
        let payload_bytes = BASE64URL_NOPAD
            .decode(entry.payload_b64.as_bytes())
            .context("decoding entry payload_b64")?;
        let payload: swarm::EntryPayload =
            serde_json::from_slice(&payload_bytes).context("parsing entry payload")?;
        if payload.epoch <= local.epoch {
            continue;
        }
        local.apply_next_entry_in_place(entry.clone())?;
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Independent-Deadline Lease Watcher
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum RevokeReason {
    SelfRevoked,
    PeerRevoked(EndpointId),
    LeaseExpired(String),
}

#[derive(Debug, Clone)]
pub enum LeaseEvent {
    Updated(VerifiedSwarm),
    LeaseValid,
    Revoked(RevokeReason),
}

pub struct LeaseWatcherHandle {
    task: JoinHandle<()>,
}

impl Drop for LeaseWatcherHandle {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// Spawns a background watcher maintaining `/v1/swarm/watch` with an independent monotonic
/// `lease.ttl` deadline that fires even if connect or catch-up stalls.
pub fn spawn_lease_watcher(
    state: Arc<StateDir>,
    lease: LeaseConfig,
    initial_lease_start: Option<Instant>,
    watched_peer: Option<EndpointId>,
    on_event: impl Fn(LeaseEvent) + Send + Sync + 'static,
) -> LeaseWatcherHandle {
    let on_event = Arc::new(on_event);
    let task = tokio::spawn(async move {
        let mut lease_expires = initial_lease_start.unwrap_or_else(Instant::now) + lease.ttl;
        let mut lease_expired_emitted = false;
        let mut backoff = Duration::from_millis(100);
        let mut last_published_epoch: u64 = 0;

        loop {
            // Check local swarm state before connecting and publish any epoch persisted by another process.
            let local = match load_state_swarm(&state) {
                Ok(Some(v)) => v,
                Ok(None) => {
                    on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                        "swarm.enabled marker disappeared".into(),
                    )));
                    return;
                }
                Err(err) => {
                    if !lease_expired_emitted {
                        lease_expired_emitted = true;
                        on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(format!(
                            "local swarm state error: {err:#}"
                        ))));
                    }
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    continue;
                }
            };
            let self_id = match state.node_key() {
                Ok(k) => k.public(),
                Err(err) => {
                    on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(format!(
                        "node.key unreadable: {err:#}"
                    ))));
                    return;
                }
            };
            if local.epoch > last_published_epoch {
                last_published_epoch = local.epoch;
                on_event(LeaseEvent::Updated(local.clone()));
            }
            if !local.is_member(&self_id) {
                on_event(LeaseEvent::Revoked(RevokeReason::SelfRevoked));
                return;
            }
            if let Some(peer) = watched_peer
                && !local.is_member(&peer)
            {
                on_event(LeaseEvent::Revoked(RevokeReason::PeerRevoked(peer)));
                return;
            }
            let client = match ControlClient::from_swarm(&state, &local) {
                Ok(c) => c,
                Err(err) => {
                    if !lease_expired_emitted && Instant::now() >= lease_expires {
                        lease_expired_emitted = true;
                        on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(format!(
                            "control client init: {err:#}"
                        ))));
                    }
                    tokio::time::sleep(backoff).await;
                    backoff = (backoff * 2).min(Duration::from_secs(2));
                    continue;
                }
            };

            // Connect to watch, racing against the independent monotonic lease deadline.
            let connect_timeout = lease.ttl.max(Duration::from_secs(5));
            let connect_res = {
                let fut = client.open_watch(local.epoch, connect_timeout);
                tokio::pin!(fut);
                loop {
                    if !lease_expired_emitted {
                        let deadline = tokio::time::Instant::from_std(lease_expires);
                        tokio::select! {
                            res = &mut fut => break res,
                            _ = tokio::time::sleep_until(deadline) => {
                                lease_expired_emitted = true;
                                on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                                    "relay control lease expired during reconnect".into()
                                )));
                            }
                        }
                    } else {
                        break fut.await;
                    }
                }
            };

            let (tls, leftover) = match connect_res {
                Ok(pair) => {
                    backoff = Duration::from_millis(100);
                    pair
                }
                Err(ControlError::Revoked(_)) => {
                    on_event(LeaseEvent::Revoked(RevokeReason::SelfRevoked));
                    return;
                }
                Err(_) => {
                    if !lease_expired_emitted {
                        let deadline = tokio::time::Instant::from_std(lease_expires);
                        tokio::select! {
                            _ = tokio::time::sleep(backoff) => {}
                            _ = tokio::time::sleep_until(deadline) => {
                                lease_expired_emitted = true;
                                on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                                    "relay control lease expired".into()
                                )));
                            }
                        }
                    } else {
                        tokio::time::sleep(backoff).await;
                    }
                    backoff = (backoff * 2).min(Duration::from_secs(2));
                    continue;
                }
            };

            // Full-duplex NDJSON watch loop.
            let (read_half, mut write_half) = tokio::io::split(tls);
            let mut reader = BufReader::new(std::io::Cursor::new(leftover).chain(read_half));
            let mut line_buf = Vec::new();
            let mut current = local;
            let mut pending_ping: Option<(String, Instant)> = None;
            let mut next_ping_at = tokio::time::Instant::now(); // immediate ping to verify tip & renew lease

            let should_stop = loop {
                let lease_sleep = async {
                    if lease_expired_emitted {
                        std::future::pending::<()>().await;
                    } else {
                        tokio::time::sleep_until(tokio::time::Instant::from_std(lease_expires))
                            .await;
                    }
                };
                tokio::select! {
                    _ = lease_sleep => {
                        lease_expired_emitted = true;
                        on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                            "relay control heartbeat lease expired".into()
                        )));
                    }
                    _ = tokio::time::sleep_until(next_ping_at), if pending_ping.is_none() => {
                        let nonce = match random_hex(16) {
                            Ok(n) => n,
                            Err(_) => break false,
                        };
                        let sent_at = Instant::now();
                        let line = match serde_json::to_string(&WatchClientMsg::Ping { nonce: nonce.clone() }) {
                            Ok(s) => format!("{s}\n"),
                            Err(_) => break false,
                        };
                        if write_half.write_all(line.as_bytes()).await.is_err()
                            || write_half.flush().await.is_err()
                        {
                            break false;
                        }
                        pending_ping = Some((nonce, sent_at));
                        next_ping_at = tokio::time::Instant::now() + lease.heartbeat;
                    }
                    read_res = read_watch_line(&mut reader, &mut line_buf) => {
                        let line = match read_res {
                            Ok(Some(l)) if !l.is_empty() => l,
                            Ok(Some(_)) => continue,
                            Ok(None) | Err(_) => break false,
                        };
                        let msg: WatchServerMsg = match serde_json::from_str(&line) {
                            Ok(m) => m,
                            Err(_) => break false,
                        };
                        match msg {
                            WatchServerMsg::Entry { entry } => {
                                let prev_epoch = current.epoch;
                                match apply_entries_in_place(&mut current, &[entry]) {
                                    Ok(()) => {
                                        if current.epoch > prev_epoch {
                                            match save_state_swarm_monotonic(&state, &current) {
                                                Ok(saved) => current = saved,
                                                Err(_) => break false,
                                            }
                                            last_published_epoch = last_published_epoch.max(current.epoch);
                                            on_event(LeaseEvent::Updated(current.clone()));
                                            if !current.is_member(&self_id) {
                                                on_event(LeaseEvent::Revoked(RevokeReason::SelfRevoked));
                                                break true;
                                            }
                                            if let Some(peer) = watched_peer
                                                && !current.is_member(&peer)
                                            {
                                                on_event(LeaseEvent::Revoked(RevokeReason::PeerRevoked(peer)));
                                                break true;
                                            }
                                        }
                                    }
                                    Err(_) => break false,
                                }
                            }
                            WatchServerMsg::Pong { nonce, epoch, tip_hash } => {
                                if let Some((expected, sent_at)) = pending_ping.take()
                                    && expected == nonce
                                {
                                    // Check local disk before renewing lease so a locally committed
                                    // kick is enforced immediately even on a continuously open watch.
                                    match load_state_swarm(&state) {
                                        Ok(Some(disk)) => {
                                            if disk.epoch > current.epoch {
                                                current = disk;
                                                last_published_epoch =
                                                    last_published_epoch.max(current.epoch);
                                                on_event(LeaseEvent::Updated(current.clone()));
                                                if !current.is_member(&self_id) {
                                                    on_event(LeaseEvent::Revoked(
                                                        RevokeReason::SelfRevoked,
                                                    ));
                                                    break true;
                                                }
                                                if let Some(peer) = watched_peer
                                                    && !current.is_member(&peer)
                                                {
                                                    on_event(LeaseEvent::Revoked(
                                                        RevokeReason::PeerRevoked(peer),
                                                    ));
                                                    break true;
                                                }
                                            }
                                        }
                                        Ok(None) | Err(_) => {
                                            on_event(LeaseEvent::Revoked(
                                                RevokeReason::LeaseExpired(
                                                    "local swarm state unavailable during heartbeat"
                                                        .into(),
                                                ),
                                            ));
                                            break true;
                                        }
                                    }
                                    if epoch != current.epoch || tip_hash != current.tip_hash_hex() {
                                        // Out of sync or relay lagging behind local disk; do not renew lease.
                                        break false;
                                    }
                                    lease_expires = sent_at + lease.ttl;
                                    lease_expired_emitted = false;
                                    on_event(LeaseEvent::LeaseValid);
                                }
                            }
                        }
                    }
                }
            };
            if should_stop {
                return;
            }
        }
    });
    LeaseWatcherHandle { task }
}

// ---------------------------------------------------------------------------
// Relay Control Server (`#[cfg(feature = "relay")]`)
// ---------------------------------------------------------------------------

#[cfg(feature = "relay")]
pub mod server {
    use super::*;
    use std::{
        collections::HashMap,
        net::SocketAddr,
        path::{Path, PathBuf},
        sync::Mutex,
    };
    use iroh::Signature;
    use tokio::{
        io::AsyncWrite,
        net::TcpListener,
        sync::{Notify, RwLock, broadcast},
    };
    use tokio_rustls::TlsAcceptor;

    use crate::{
        relay::RelayAdmissions,
        state::{lock_file, read_private, write_private},
    };

    const CHALLENGE_TTL: Duration = Duration::from_secs(30);
    const MAX_PENDING_CHALLENGES: usize = 4096;
    const MAX_CHALLENGES_PER_ID: usize = 32;
    const MAX_PREAUTH_CONNECTIONS: usize = 64;
    const MAX_ACTIVE_WATCHES: usize = 128;
    const PREAUTH_IO_TIMEOUT: Duration = Duration::from_secs(10);
    const WATCH_WRITE_TIMEOUT: Duration = Duration::from_secs(10);
    const WATCH_IDLE_TIMEOUT: Duration = Duration::from_secs(90);
    const WATCH_CATCHUP_BATCH: usize = 64;

    struct RelaySwarmInner {
        state: Option<VerifiedSwarm>,
        tx: broadcast::Sender<(u64, SignedEntry)>,
    }

    pub struct RelaySwarmStore {
        dir: PathBuf,
        inner: RwLock<RelaySwarmInner>,
        challenges: Mutex<HashMap<String, (EndpointId, Instant)>>,
        batch_byte_budget: usize,
        pub(crate) relay_admissions: RelayAdmissions,
        watch_revocations: Notify,
    }

    impl std::fmt::Debug for RelaySwarmStore {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.debug_struct("RelaySwarmStore").field("dir", &self.dir).finish()
        }
    }

    pub enum CommitOutcome {
        Committed { epoch: u64, tip_hash: String },
        Conflict { epoch: u64, tip_hash: String },
        Forbidden(String),
    }

    #[derive(Debug)]
    pub enum AuthError {
        /// Retryable auth failure (expired/unknown challenge, bad headers, uninitialized relay).
        Retryable(u16, String),
        /// Confirmed non-member in initialized swarm (revoked).
        NotMember(String),
    }

    impl RelaySwarmStore {
        pub fn open(dir: &Path) -> Result<Self> {
            Self::open_with_budget(dir, DEFAULT_BATCH_BYTE_BUDGET)
        }

        pub fn open_with_budget(dir: &Path, batch_byte_budget: usize) -> Result<Self> {
            let (tx, _) = broadcast::channel(256);
            let state = match read_private(&dir.join("swarm.log"))? {
                Some(bytes) => Some(swarm::verify_log(&bytes, None).context("verifying relay swarm.log")?),
                None => None,
            };
            Ok(Self {
                dir: dir.to_path_buf(),
                inner: RwLock::new(RelaySwarmInner { state, tx }),
                challenges: Mutex::new(HashMap::new()),
                batch_byte_budget,
                relay_admissions: RelayAdmissions::default(),
                watch_revocations: Notify::new(),
            })
        }

        /// Reloads `swarm.log` from disk if it appeared after startup (e.g., `init_swarm`).
        pub async fn reload_if_needed(&self) -> Result<()> {
            if self.inner.read().await.state.is_some() {
                return Ok(());
            }
            let Some(bytes) = read_private(&self.dir.join("swarm.log"))? else {
                return Ok(());
            };
            let mut guard = self.inner.write().await;
            if guard.state.is_some() {
                return Ok(());
            }
            let verified = swarm::verify_log(&bytes, None)?;
            guard.state = Some(verified);
            Ok(())
        }

        pub async fn is_initialized(&self) -> Result<bool> {
            self.reload_if_needed().await?;
            let guard = self.inner.read().await;
            Ok(guard.state.is_some())
        }

        pub async fn is_active_member(&self, id: &EndpointId) -> Result<bool> {
            self.with_active_member(id, || {}).await
        }

        // Record relay admissions under the same lock that orders membership commits.
        pub(crate) async fn with_active_member(
            &self,
            id: &EndpointId,
            on_active: impl FnOnce(),
        ) -> Result<bool> {
            self.reload_if_needed().await?;
            let guard = self.inner.read().await;
            let active = guard.state.as_ref().is_some_and(|s| s.is_member(id));
            if active {
                on_active();
            }
            Ok(active)
        }

        pub fn issue_challenge(&self, id: EndpointId) -> Result<String> {
            let challenge = random_hex(32)?;
            let mut map = self.challenges.lock().expect("challenge lock");
            let now = Instant::now();
            map.retain(|_, (_, at)| now.duration_since(*at) <= CHALLENGE_TTL);

            // Enforce per-EndpointId cap by evicting the oldest pending challenge(s) for `id`,
            // so flooding one known public key cannot exhaust the global table for other members.
            let id_count = map.values().filter(|(entry_id, _)| *entry_id == id).count();
            if id_count >= MAX_CHALLENGES_PER_ID {
                if let Some(oldest_key) = map
                    .iter()
                    .filter(|(_, (entry_id, _))| *entry_id == id)
                    .min_by_key(|(_, (_, at))| *at)
                    .map(|(k, _)| k.clone())
                {
                    map.remove(&oldest_key);
                }
            }

            if map.len() >= MAX_PENDING_CHALLENGES {
                bail!("too many pending auth challenges");
            }
            map.insert(challenge.clone(), (id, now));
            Ok(challenge)
        }

        pub async fn verify_auth(
            &self,
            headers: &HashMap<String, String>,
            method: &str,
            path_and_query: &str,
            body: &[u8],
        ) -> Result<EndpointId, AuthError> {
            let id_str = headers
                .get("x-cterm-id")
                .ok_or_else(|| AuthError::Retryable(401, "missing X-Cterm-Id".into()))?;
            let challenge_hex = headers
                .get("x-cterm-challenge")
                .ok_or_else(|| AuthError::Retryable(401, "missing X-Cterm-Challenge".into()))?;
            let sig_b64 = headers
                .get("x-cterm-sig")
                .ok_or_else(|| AuthError::Retryable(401, "missing X-Cterm-Sig".into()))?;
            let id: EndpointId = id_str
                .parse()
                .map_err(|_| AuthError::Retryable(401, "bad X-Cterm-Id".into()))?;

            // Atomically consume single-use challenge.
            let issued = {
                let mut map = self.challenges.lock().expect("challenge lock");
                map.remove(challenge_hex)
            };
            let (issued_id, issued_at) = issued.ok_or_else(|| {
                AuthError::Retryable(401, "unknown or already used challenge".into())
            })?;
            if issued_id != id || issued_at.elapsed() > CHALLENGE_TTL {
                return Err(AuthError::Retryable(401, "expired or mismatched challenge".into()));
            }

            let challenge_bytes = HEXLOWER
                .decode(challenge_hex.as_bytes())
                .map_err(|_| AuthError::Retryable(401, "bad challenge hex".into()))?;
            let sig_bytes = BASE64URL_NOPAD
                .decode(sig_b64.as_bytes())
                .map_err(|_| AuthError::Retryable(401, "bad signature encoding".into()))?;
            let sig_arr: [u8; 64] = sig_bytes
                .as_slice()
                .try_into()
                .map_err(|_| AuthError::Retryable(401, "signature must be 64 bytes".into()))?;
            let sig = Signature::from_bytes(&sig_arr);
            id.verify(&auth_sign_message(&challenge_bytes, method, path_and_query, body), &sig)
                .map_err(|_| AuthError::Retryable(401, "invalid auth signature".into()))?;

            if !self.is_initialized().await.unwrap_or(false) {
                return Err(AuthError::Retryable(503, "swarm not yet initialized on relay".into()));
            }
            match self.is_active_member(&id).await {
                Ok(true) => Ok(id),
                Ok(false) => Err(AuthError::NotMember("not an active swarm member".into())),
                Err(err) => Err(AuthError::Retryable(503, format!("swarm state unavailable: {err:#}"))),
            }
        }

        pub async fn commit_entry(
            &self,
            caller: EndpointId,
            entry: SignedEntry,
        ) -> Result<CommitOutcome> {
            self.reload_if_needed().await?;
            let mut guard = self.inner.write().await;
            let Some(current) = guard.state.as_ref() else {
                return Ok(CommitOutcome::Forbidden("swarm not initialized".into()));
            };
            if !current.is_admin(&caller) {
                return Ok(CommitOutcome::Forbidden("caller is not an active admin".into()));
            }
            let payload_bytes = match BASE64URL_NOPAD.decode(entry.payload_b64.as_bytes()) {
                Ok(b) => b,
                Err(_) => return Ok(CommitOutcome::Forbidden("invalid payload_b64".into())),
            };
            let payload: swarm::EntryPayload = match serde_json::from_slice(&payload_bytes) {
                Ok(p) => p,
                Err(_) => return Ok(CommitOutcome::Forbidden("invalid payload JSON".into())),
            };
            if payload.signer != caller {
                return Ok(CommitOutcome::Forbidden("entry signer does not match caller".into()));
            }
            if payload.epoch != current.epoch + 1 {
                return Ok(CommitOutcome::Conflict {
                    epoch: current.epoch,
                    tip_hash: current.tip_hash_hex(),
                });
            }
            let next = verify_next_entry(current, &entry)?;
            let serialized = swarm::serialize_log(&next.entries)?;
            let dir = self.dir.clone();
            lock_file(&dir.join("swarm.lock"), || {
                write_private(&dir.join("swarm.log"), &serialized)
            })?;
            let epoch = next.epoch;
            let tip_hash = next.tip_hash_hex();
            if current.revoked.len() != next.revoked.len() {
                self.relay_admissions.revoke(next.revoked.difference(&current.revoked).copied());
                self.watch_revocations.notify_waiters();
            }
            guard.state = Some(next);
            let _ = guard.tx.send((epoch, entry));
            Ok(CommitOutcome::Committed { epoch, tip_hash })
        }

        async fn entries_since(
            &self,
            caller: EndpointId,
            since: u64,
        ) -> Result<Option<(u64, String, Vec<SignedEntry>, bool)>> {
            self.reload_if_needed().await?;
            let guard = self.inner.read().await;
            let Some(current) = guard.state.as_ref().filter(|s| s.is_member(&caller)) else {
                return Ok(None);
            };
            let start = (since as usize).min(current.entries.len());
            let mut batch = Vec::new();
            let mut bytes_used = 0usize;
            for entry in &current.entries[start..] {
                let sz = serde_json::to_vec(entry)?.len();
                if !batch.is_empty() && bytes_used + sz > self.batch_byte_budget {
                    break;
                }
                bytes_used += sz;
                batch.push(entry.clone());
            }
            let has_more = start + batch.len() < current.entries.len();
            Ok(Some((current.epoch, current.tip_hash_hex(), batch, has_more)))
        }
    }

    pub async fn spawn_control_server(
        listen: SocketAddr,
        tls: rustls::ServerConfig,
        store: Arc<RelaySwarmStore>,
    ) -> Result<(SocketAddr, tokio::sync::watch::Sender<bool>, JoinHandle<()>)> {
        let listener = TcpListener::bind(listen)
            .await
            .with_context(|| format!("binding relay control listener on {listen}"))?;
        let bound = listener.local_addr()?;
        let acceptor = TlsAcceptor::from(Arc::new(tls));
        let preauth_sem = Arc::new(tokio::sync::Semaphore::new(MAX_PREAUTH_CONNECTIONS));
        let watch_sem = Arc::new(tokio::sync::Semaphore::new(MAX_ACTIVE_WATCHES));
        let (shutdown_tx, mut shutdown_rx) = tokio::sync::watch::channel(false);
        let task = tokio::spawn(async move {
            loop {
                let (tcp, _peer) = tokio::select! {
                    _ = shutdown_rx.changed() => break,
                    res = listener.accept() => match res {
                        Ok(pair) => pair,
                        Err(_) => continue,
                    }
                };
                let Ok(permit) = preauth_sem.clone().try_acquire_owned() else {
                    drop(tcp);
                    continue;
                };
                let _ = tcp.set_nodelay(true);
                let acceptor = acceptor.clone();
                let store = store.clone();
                let watch_sem = watch_sem.clone();
                let mut conn_shutdown = shutdown_rx.clone();
                tokio::spawn(async move {
                    let tls_stream = tokio::select! {
                        _ = conn_shutdown.changed() => return,
                        res = tokio::time::timeout(PREAUTH_IO_TIMEOUT, acceptor.accept(tcp)) => match res {
                            Ok(Ok(s)) => s,
                            _ => return,
                        }
                    };
                    tokio::select! {
                        _ = conn_shutdown.changed() => {}
                        res = handle_connection(tls_stream, store, permit, watch_sem) => {
                            if let Err(err) = res {
                                eprintln!("cterm-net relay control: {err:#}");
                            }
                        }
                    }
                });
            }
        });
        Ok((bound, shutdown_tx, task))
    }

    async fn write_json_response<W: AsyncWrite + Unpin>(
        writer: &mut W,
        status: u16,
        reason: &str,
        body: &[u8],
    ) -> Result<()> {
        let head = format!(
            "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        writer.write_all(head.as_bytes()).await?;
        writer.write_all(body).await?;
        writer.flush().await?;
        Ok(())
    }

    async fn handle_connection(
        mut tls: tokio_rustls::server::TlsStream<TcpStream>,
        store: Arc<RelaySwarmStore>,
        preauth_permit: tokio::sync::OwnedSemaphorePermit,
        watch_sem: Arc<tokio::sync::Semaphore>,
    ) -> Result<()> {
        let intake_deadline = Instant::now() + PREAUTH_IO_TIMEOUT;
        let head_rem = intake_deadline.saturating_duration_since(Instant::now());
        let (head, leftover) = tokio::time::timeout(head_rem, read_head_bytes(&mut tls))
            .await
            .map_err(|_| anyhow!("HTTP header read timed out"))??;
        let mut header_slots = [httparse::EMPTY_HEADER; 32];
        let mut req = httparse::Request::new(&mut header_slots);
        match req.parse(&head).context("parsing HTTP request")? {
            httparse::Status::Complete(_) => {}
            httparse::Status::Partial => bail!("incomplete HTTP request headers"),
        }
        let method = req.method.ok_or_else(|| anyhow!("missing HTTP method"))?.to_string();
        let path_and_query = req.path.ok_or_else(|| anyhow!("missing HTTP path"))?.to_string();
        let mut headers = HashMap::new();
        for h in req.headers.iter() {
            headers.insert(
                h.name.to_ascii_lowercase(),
                String::from_utf8_lossy(h.value).trim().to_string(),
            );
        }
        let content_length: usize = headers
            .get("content-length")
            .map(|v| v.parse())
            .transpose()
            .context("invalid Content-Length")?
            .unwrap_or(0);

        let (path, query) = path_and_query.split_once('?').unwrap_or((&path_and_query, ""));

        // Unauthenticated challenge issuance (still checks active membership).
        if method == "POST" && path == "/v1/auth/challenge" {
            let body_rem = intake_deadline.saturating_duration_since(Instant::now());
            let body = tokio::time::timeout(body_rem, read_exact_body(&mut tls, leftover, content_length))
                .await
                .map_err(|_| anyhow!("HTTP body read timed out"))??;
            let req_obj: ChallengeReq = match serde_json::from_slice(&body) {
                Ok(r) => r,
                Err(_) => {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad json\"}").await;
                }
            };
            let Ok(id) = req_obj.id.parse::<EndpointId>() else {
                return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad id\"}").await;
            };
            if !store.is_initialized().await.unwrap_or(false) {
                // Retryable 503 during Stage 2->3 migration cutover before relay genesis is activated.
                return write_json_response(
                    &mut tls,
                    503,
                    "Service Unavailable",
                    b"{\"error\":\"swarm not yet initialized on relay\"}",
                )
                .await;
            }
            if !store.is_active_member(&id).await.unwrap_or(false) {
                return write_json_response(&mut tls, 403, "Forbidden", b"{\"error\":\"not an active member\"}").await;
            }
            let challenge = match store.issue_challenge(id) {
                Ok(c) => c,
                Err(_) => {
                    return write_json_response(
                        &mut tls,
                        429,
                        "Too Many Requests",
                        b"{\"error\":\"too many pending challenges\"}",
                    )
                    .await;
                }
            };
            let resp = serde_json::to_vec(&ChallengeResp { challenge })?;
            return write_json_response(&mut tls, 200, "OK", &resp).await;
        }

        // All other endpoints require challenge-response auth.
        let body = if path == "/v1/swarm/watch" {
            Vec::new()
        } else {
            let body_rem = intake_deadline.saturating_duration_since(Instant::now());
            tokio::time::timeout(body_rem, read_exact_body(&mut tls, leftover.clone(), content_length))
                .await
                .map_err(|_| anyhow!("HTTP body read timed out"))??
        };
        let caller = match store
            .verify_auth(&headers, &method, &path_and_query, &body)
            .await
        {
            Ok(id) => id,
            Err(AuthError::NotMember(msg)) => {
                let err_body = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                return write_json_response(&mut tls, 403, "Forbidden", &err_body).await;
            }
            Err(AuthError::Retryable(code, msg)) => {
                let reason = if code == 503 { "Service Unavailable" } else { "Unauthorized" };
                let err_body = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                return write_json_response(&mut tls, code, reason, &err_body).await;
            }
        };
        // Release pre-auth concurrency slot once caller is authenticated.
        drop(preauth_permit);

        match (method.as_str(), path) {
            ("POST", "/v1/swarm/commit") => {
                let entry: SignedEntry = match serde_json::from_slice(&body) {
                    Ok(e) => e,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad entry\"}").await;
                    }
                };
                match store.commit_entry(caller, entry).await {
                    Ok(CommitOutcome::Committed { epoch, tip_hash }) => {
                        let resp = serde_json::to_vec(&CommitResp { epoch, tip_hash })?;
                        write_json_response(&mut tls, 200, "OK", &resp).await
                    }
                    Ok(CommitOutcome::Conflict { epoch, tip_hash }) => {
                        let resp = serde_json::to_vec(&CommitResp { epoch, tip_hash })?;
                        write_json_response(&mut tls, 409, "Conflict", &resp).await
                    }
                    Ok(CommitOutcome::Forbidden(msg)) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                        write_json_response(&mut tls, 403, "Forbidden", &resp).await
                    }
                    Err(err) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": format!("{err:#}")}))?;
                        write_json_response(&mut tls, 400, "Bad Request", &resp).await
                    }
                }
            }
            ("GET", "/v1/swarm/log") => {
                let since = parse_since(query);
                let Some((epoch, tip_hash, entries, has_more)) = store.entries_since(caller, since).await? else {
                    return write_json_response(&mut tls, 403, "Forbidden", b"{\"error\":\"not an active member\"}").await;
                };
                let resp = serde_json::to_vec(&LogResp { epoch, tip_hash, entries, has_more })?;
                write_json_response(&mut tls, 200, "OK", &resp).await
            }
            ("POST", "/v1/swarm/freshness") => {
                let req_obj: FreshnessReq = match serde_json::from_slice(&body) {
                    Ok(r) => r,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad freshness req\"}").await;
                    }
                };
                let Some((epoch, tip_hash, entries, has_more)) =
                    store.entries_since(caller, req_obj.since_epoch).await?
                else {
                    return write_json_response(&mut tls, 403, "Forbidden", b"{\"error\":\"not an active member\"}").await;
                };
                let resp = serde_json::to_vec(&FreshnessResp {
                    nonce: req_obj.nonce,
                    epoch,
                    tip_hash,
                    entries,
                    has_more,
                })?;
                write_json_response(&mut tls, 200, "OK", &resp).await
            }
            ("GET", "/v1/swarm/watch") => {
                let upgrade_ok = headers
                    .get("upgrade")
                    .is_some_and(|v| v.eq_ignore_ascii_case(WATCH_UPGRADE_PROTO));
                if !upgrade_ok {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"missing upgrade header\"}").await;
                }
                let Ok(watch_permit) = watch_sem.try_acquire_owned() else {
                    return write_json_response(
                        &mut tls,
                        503,
                        "Service Unavailable",
                        b"{\"error\":\"too many active watch streams\"}",
                    )
                    .await;
                };
                let since = parse_since(query);
                handle_watch(tls, leftover, store, caller, since, watch_permit).await
            }
            _ => write_json_response(&mut tls, 404, "Not Found", b"{\"error\":\"not found\"}").await,
        }
    }

    fn parse_since(query: &str) -> u64 {
        for (k, v) in url::form_urlencoded::parse(query.as_bytes()) {
            if k == "since"
                && let Ok(n) = v.parse::<u64>()
            {
                return n;
            }
        }
        0
    }

    async fn write_watch_frame<W: AsyncWrite + Unpin>(
        writer: &mut W,
        bytes: &[u8],
        store: &RelaySwarmStore,
        caller: &EndpointId,
    ) -> Result<bool> {
        use std::task::{Poll, ready};

        let write = async {
            writer.write_all(bytes).await?;
            writer.flush().await
        };
        let membership = store.inner.read();
        let revoked = store.watch_revocations.notified();
        tokio::pin!(write, membership, revoked);
        let write_if_active = std::future::poll_fn(|cx| {
            // A revocation must wake this task even when the socket is not writable.
            while revoked.as_mut().poll(cx).is_ready() {
                revoked.set(store.watch_revocations.notified());
            }
            let guard = ready!(membership.as_mut().poll(cx));
            if !guard.state.as_ref().is_some_and(|s| s.is_member(caller)) {
                return Poll::Ready(Ok(false));
            }
            // Order each write poll against commits without holding the lock while blocked.
            let result = write.as_mut().poll(cx);
            if result.is_pending() {
                membership.set(store.inner.read());
            }
            result.map(|r| r.map(|()| true))
        });
        Ok(tokio::time::timeout(WATCH_WRITE_TIMEOUT, write_if_active)
            .await
            .map_err(|_| anyhow!("watch stream write timed out"))??)
    }

    async fn handle_watch(
        mut tls: tokio_rustls::server::TlsStream<TcpStream>,
        leftover: Vec<u8>,
        store: Arc<RelaySwarmStore>,
        caller: EndpointId,
        since: u64,
        _watch_permit: tokio::sync::OwnedSemaphorePermit,
    ) -> Result<()> {
        // Subscribe BEFORE reading catch-up so no committed entry is missed.
        let (mut rx, mut cursor, target) = {
            let guard = store.inner.read().await;
            let Some(current) = guard.state.as_ref().filter(|s| s.is_member(&caller)) else {
                return Ok(());
            };
            let target = current.entries.len();
            (guard.tx.subscribe(), (since as usize).min(target), target)
        };

        let upgrade_head = format!(
            "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: {WATCH_UPGRADE_PROTO}\r\n\r\n"
        );
        if !write_watch_frame(&mut tls, upgrade_head.as_bytes(), &store, &caller).await? {
            return Ok(());
        }

        let (read_half, mut write_half) = tokio::io::split(tls);
        let mut reader = BufReader::new(std::io::Cursor::new(leftover).chain(read_half));

        // Stream catch-up in bounded batches rather than cloning the entire history at once.
        let mut out = Vec::new();
        while cursor < target {
            out.clear();
            let end = (cursor + WATCH_CATCHUP_BATCH).min(target);
            {
                let guard = store.inner.read().await;
                let Some(current) = guard.state.as_ref().filter(|s| s.is_member(&caller)) else {
                    return Ok(());
                };
                for entry in &current.entries[cursor..end] {
                    append_watch_entry(&mut out, entry)?;
                }
            }
            if !write_watch_frame(&mut write_half, &out, &store, &caller).await? {
                return Ok(());
            }
            cursor = end;
        }

        let mut last_sent_epoch = since.max(cursor as u64);
        let mut line_buf = Vec::new();
        let mut idle_deadline = tokio::time::Instant::now() + WATCH_IDLE_TIMEOUT;
        loop {
            tokio::select! {
                _ = tokio::time::sleep_until(idle_deadline) => {
                    return Ok(());
                }
                recv = rx.recv() => {
                    match recv {
                        Ok((epoch, entry)) => {
                            if epoch > last_sent_epoch {
                                last_sent_epoch = epoch;
                                out.clear();
                                append_watch_entry(&mut out, &entry)?;
                                if !write_watch_frame(&mut write_half, &out, &store, &caller).await? {
                                    return Ok(());
                                }
                            } else if !store.is_active_member(&caller).await? {
                                // Even an entry below the requested cursor can revoke this watch.
                                return Ok(());
                            }
                        }
                        Err(broadcast::error::RecvError::Lagged(_)) => return Ok(()),
                        Err(broadcast::error::RecvError::Closed) => return Ok(()),
                    }
                }
                line_res = read_watch_line(&mut reader, &mut line_buf) => {
                    let Some(line) = line_res? else {
                        return Ok(());
                    };
                    if line.is_empty() {
                        continue;
                    }
                    idle_deadline = tokio::time::Instant::now() + WATCH_IDLE_TIMEOUT;
                    let msg: WatchClientMsg = serde_json::from_str(&line)?;
                    match msg {
                        WatchClientMsg::Ping { nonce } => {
                            out.clear();
                            {
                                let guard = store.inner.read().await;
                                let Some(cur) = guard.state.as_ref().filter(|s| s.is_member(&caller)) else {
                                    return Ok(());
                                };
                                loop {
                                    match rx.try_recv() {
                                        Ok((epoch, entry)) if epoch > last_sent_epoch => {
                                            last_sent_epoch = epoch;
                                            append_watch_entry(&mut out, &entry)?;
                                        }
                                        Ok(_) => {}
                                        Err(broadcast::error::TryRecvError::Empty) => break,
                                        Err(broadcast::error::TryRecvError::Lagged(_))
                                        | Err(broadcast::error::TryRecvError::Closed) => return Ok(()),
                                    }
                                }
                                serde_json::to_writer(&mut out, &WatchServerMsg::Pong {
                                    nonce,
                                    epoch: cur.epoch,
                                    tip_hash: cur.tip_hash_hex(),
                                })?;
                                out.push(b'\n');
                            }
                            if !write_watch_frame(&mut write_half, &out, &store, &caller).await? {
                                return Ok(());
                            }
                        }
                    }
                }
            }
        }
    }

    fn append_watch_entry(out: &mut Vec<u8>, entry: &SignedEntry) -> Result<()> {
        #[derive(Serialize)]
        #[serde(tag = "op", rename_all = "lowercase")]
        enum EntryFrame<'a> {
            Entry { entry: &'a SignedEntry },
        }
        serde_json::to_writer(&mut *out, &EntryFrame::Entry { entry })?;
        out.push(b'\n');
        Ok(())
    }
}

#[cfg(all(test, feature = "relay"))]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use crate::relay;

    #[tokio::test(flavor = "multi_thread")]
    async fn challenge_is_single_use_and_bound_to_method_path_body() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();
        let founder_state = StateDir::open(dir.path().join("founder")).unwrap();
        let founder_key = founder_state.node_key().unwrap();
        let relay_url: RelayUrl = "https://127.0.0.1:40000".parse().unwrap();
        let genesis = swarm::create_genesis(
            &founder_key,
            "founder",
            true,
            swarm::RelayInfo::from_der(relay_url, &ca),
            vec![],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();

        let store = server::RelaySwarmStore::open(&relay_dir).unwrap();
        let ch_hex = store.issue_challenge(founder_key.public()).unwrap();
        let ch_bytes = HEXLOWER.decode(ch_hex.as_bytes()).unwrap();
        let sig = founder_key.sign(&auth_sign_message(&ch_bytes, "GET", "/v1/swarm/log?since=0", b""));
        let mut headers = HashMap::new();
        headers.insert("x-cterm-id".into(), founder_key.public().to_string());
        headers.insert("x-cterm-challenge".into(), ch_hex.clone());
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&sig.to_bytes()));

        // Wrong path fails (and consumes the single-use challenge).
        assert!(store.verify_auth(&headers, "GET", "/v1/swarm/log?since=1", b"").await.is_err());

        // Replaying the same challenge with the right path also fails because it was consumed.
        assert!(store.verify_auth(&headers, "GET", "/v1/swarm/log?since=0", b"").await.is_err());

        // Fresh challenge succeeds once, then replay fails.
        let ch2_hex = store.issue_challenge(founder_key.public()).unwrap();
        let ch2_bytes = HEXLOWER.decode(ch2_hex.as_bytes()).unwrap();
        let sig2 = founder_key.sign(&auth_sign_message(&ch2_bytes, "POST", "/v1/swarm/freshness", b"body"));
        headers.insert("x-cterm-challenge".into(), ch2_hex);
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&sig2.to_bytes()));
        assert!(store.verify_auth(&headers, "POST", "/v1/swarm/freshness", b"body").await.is_ok());
        assert!(store.verify_auth(&headers, "POST", "/v1/swarm/freshness", b"body").await.is_err());
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn paginated_catch_up_spans_multiple_batches() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let founder_state = StateDir::open(dir.path().join("founder")).unwrap();
        let founder_key = founder_state.node_key().unwrap();

        // Start a control server with a tiny batch budget (1 byte -> 1 entry per batch).
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let control_port = listener.local_addr().unwrap().port();
        drop(listener);
        let relay_url: RelayUrl = format!("https://127.0.0.1:{}", control_port - 1).parse().unwrap();

        let s1 = swarm::create_genesis(
            &founder_key,
            "founder",
            true,
            swarm::RelayInfo::from_der(relay_url.clone(), &ca),
            vec![],
        )
        .unwrap();
        let genesis_bytes = swarm::serialize_log(&s1.entries).unwrap();
        swarm::install_verified_log(&founder_state, &genesis_bytes).unwrap();
        relay::init_swarm(&relay_dir, &genesis_bytes).unwrap();

        let store = Arc::new(server::RelaySwarmStore::open_with_budget(&relay_dir, 1).unwrap());
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let (_addr, _shutdown, _task) = server::spawn_control_server(
            std::net::SocketAddr::from(([127, 0, 0, 1], control_port)),
            tls,
            store.clone(),
        )
        .await
        .unwrap();

        // Commit 3 additional epochs directly on the store.
        let mut tip = s1.clone();
        for i in 0..3 {
            let p = SecretKey::generate().public();
            let entry = swarm::propose_add_member(
                &tip,
                &founder_key,
                swarm::MemberRecord {
                    id: p,
                    label: format!("node-{i}"),
                    role: swarm::Role::Member,
                    serves: true,
                },
            )
            .unwrap()
            .unwrap();
            tip = verify_next_entry(&tip, &entry).unwrap();
            assert!(matches!(
                store.commit_entry(founder_key.public(), entry).await.unwrap(),
                server::CommitOutcome::Committed { .. }
            ));
        }

        // Founder is still at epoch 1 locally; pull must paginate across 3 batches to reach epoch 4.
        let client = ControlClient::from_state(&founder_state).unwrap();
        let caught_up = client.pull(&founder_state, Duration::from_secs(5)).await.unwrap();
        assert_eq!(caught_up.epoch, 4);
        assert_eq!(caught_up.tip_hash, tip.tip_hash);

        // Concurrent commit between pagination pages: catch_up_to starts with an older target_epoch (4)
        // while the relay has already moved ahead to epoch 6; it must advance cleanly without rejecting
        // the healthy relay as stale.
        let mut tip2 = tip.clone();
        for i in 3..5 {
            let p = SecretKey::generate().public();
            let entry = swarm::propose_add_member(
                &tip2,
                &founder_key,
                swarm::MemberRecord {
                    id: p,
                    label: format!("node-{i}"),
                    role: swarm::Role::Member,
                    serves: true,
                },
            )
            .unwrap()
            .unwrap();
            tip2 = verify_next_entry(&tip2, &entry).unwrap();
            assert!(matches!(
                store.commit_entry(founder_key.public(), entry).await.unwrap(),
                server::CommitOutcome::Committed { .. }
            ));
        }
        let advanced = client
            .catch_up_to(&founder_state, vec![], 4, &tip.tip_hash_hex(), true, Duration::from_secs(5))
            .await
            .unwrap();
        assert_eq!(advanced.epoch, 6);
        assert_eq!(advanced.tip_hash, tip2.tip_hash);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn revoked_watch_with_future_cursor_cannot_read_later_roster() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let founder = SecretKey::generate();
        let member = StateDir::open(dir.path().join("member")).unwrap();
        let member_id = member.node_key().unwrap().public();
        let store = Arc::new(server::RelaySwarmStore::open(&relay_dir).unwrap());
        let (addr, _shutdown, _task) = server::spawn_control_server(
            (ip, 0).into(),
            tls,
            store.clone(),
        ).await.unwrap();
        let url: RelayUrl = format!("https://127.0.0.1:{}", addr.port() - 1).parse().unwrap();
        member.set_relay(&url, &ca).unwrap();
        let genesis = swarm::create_genesis(
            &founder,
            "founder",
            true,
            swarm::RelayInfo::from_der(url, &ca),
            vec![swarm::MemberRecord {
                id: member_id,
                label: "member".into(),
                role: swarm::Role::Member,
                serves: false,
            }],
        ).unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();

        let timeout = Duration::from_secs(5);
        let (mut watch, leftover) = ControlClient::from_state(&member).unwrap()
            .open_watch(2, timeout).await.unwrap();
        assert!(leftover.is_empty(), "future cursor must not have catch-up entries");

        let kick = swarm::propose_kick(&genesis, &founder, member_id).unwrap().unwrap();
        let kicked = verify_next_entry(&genesis, &kick).unwrap();
        let later = swarm::propose_add_member(&kicked, &founder, swarm::MemberRecord {
            id: SecretKey::generate().public(),
            label: "new member".into(),
            role: swarm::Role::Member,
            serves: false,
        }).unwrap().unwrap();
        for entry in [kick, later] {
            assert!(matches!(
                store.commit_entry(founder.public(), entry).await.unwrap(),
                server::CommitOutcome::Committed { .. }
            ));
        }

        let mut leaked = [0u8; 1];
        match tokio::time::timeout(timeout, watch.read(&mut leaked)).await
            .expect("revoked watch stayed open")
        {
            Ok(0) => {}
            Err(err) if err.kind() == std::io::ErrorKind::UnexpectedEof => {}
            result => panic!("revoked watch received roster data instead of closing: {result:?}"),
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn watch_line_reader_is_cancel_safe_across_fragmentation() {
        let (mut writer, reader_raw) = tokio::io::duplex(256);
        let mut reader = BufReader::new(reader_raw);
        let mut buf = Vec::new();

        // Send only the first half of an NDJSON frame.
        writer.write_all(b"{\"op\":\"pong\",\"nonce\":\"abc").await.unwrap();

        // Simulate tokio::select! cancelling read_watch_line before the newline arrives.
        let first = tokio::time::timeout(
            Duration::from_millis(30),
            read_watch_line(&mut reader, &mut buf),
        )
        .await;
        assert!(first.is_err(), "partial frame must not resolve before newline");

        // Now send the rest of the frame; the next read_watch_line must return the intact line.
        writer
            .write_all(b"\",\"epoch\":2,\"tip_hash\":\"00\"}\n")
            .await
            .unwrap();
        let line = read_watch_line(&mut reader, &mut buf).await.unwrap().unwrap();
        assert_eq!(line, "{\"op\":\"pong\",\"nonce\":\"abc\",\"epoch\":2,\"tip_hash\":\"00\"}");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn per_id_challenge_cap_evicts_oldest_without_blocking_other_members() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();
        let m1 = StateDir::open(dir.path().join("m1")).unwrap();
        let m2 = StateDir::open(dir.path().join("m2")).unwrap();
        let k1 = m1.node_key().unwrap();
        let k2 = m2.node_key().unwrap();
        let relay_url: RelayUrl = "https://127.0.0.1:40000".parse().unwrap();
        let genesis = swarm::create_genesis(
            &k1,
            "m1",
            true,
            swarm::RelayInfo::from_der(relay_url, &ca),
            vec![swarm::MemberRecord {
                id: k2.public(),
                label: "m2".into(),
                role: swarm::Role::Admin,
                serves: false,
            }],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();

        let store = server::RelaySwarmStore::open(&relay_dir).unwrap();
        let first_ch = store.issue_challenge(k1.public()).unwrap();
        for _ in 0..64 {
            store.issue_challenge(k1.public()).unwrap();
        }
        // Oldest challenge for m1 was evicted.
        let sig = k1.sign(&auth_sign_message(
            &HEXLOWER.decode(first_ch.as_bytes()).unwrap(),
            "GET",
            "/v1/swarm/log?since=0",
            b"",
        ));
        let mut headers = HashMap::new();
        headers.insert("x-cterm-id".into(), k1.public().to_string());
        headers.insert("x-cterm-challenge".into(), first_ch);
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&sig.to_bytes()));
        assert!(store.verify_auth(&headers, "GET", "/v1/swarm/log?since=0", b"").await.is_err());

        // m2 is completely unaffected and can still authenticate.
        let ch2 = store.issue_challenge(k2.public()).unwrap();
        let sig2 = k2.sign(&auth_sign_message(
            &HEXLOWER.decode(ch2.as_bytes()).unwrap(),
            "GET",
            "/v1/swarm/log?since=0",
            b"",
        ));
        headers.insert("x-cterm-id".into(), k2.public().to_string());
        headers.insert("x-cterm-challenge".into(), ch2);
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&sig2.to_bytes()));
        assert!(store.verify_auth(&headers, "GET", "/v1/swarm/log?since=0", b"").await.is_ok());

        // Evicted/unknown challenge returns Retryable(401), NOT NotMember(403), so watchers retry cleanly.
        let retry_err = store
            .verify_auth(&headers, "GET", "/v1/swarm/log?since=0", b"")
            .await
            .unwrap_err();
        assert!(
            matches!(retry_err, server::AuthError::Retryable(401, _)),
            "consumed/expired challenge must be Retryable(401), got {retry_err:?}"
        );
    }
}
