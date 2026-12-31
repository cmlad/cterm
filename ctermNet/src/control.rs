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
const JOIN_CHALLENGE_PROOF_DOMAIN: &[u8] = b"cterm-join-challenge-v1\0";
const WATCH_UPGRADE_PROTO: &str = "cterm-watch-v1";

fn join_challenge_proof(secret_hash: &blake3::Hash, joiner: &EndpointId) -> blake3::Hash {
    let mut hasher = blake3::Hasher::new();
    hasher.update(JOIN_CHALLENGE_PROOF_DOMAIN);
    hasher.update(secret_hash.as_bytes());
    hasher.update(joiner.as_bytes());
    hasher.finalize()
}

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
    OfferGone,
    Transport(anyhow::Error),
}

impl std::fmt::Display for ControlError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Revoked(msg) => write!(f, "revoked: {msg}"),
            Self::PeerRevoked(id) => write!(f, "peer {id} is not an active swarm member"),
            Self::Conflict { epoch, .. } => write!(f, "commit conflict at epoch {epoch}"),
            Self::OfferGone => write!(f, "join offer is no longer active"),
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    relay_version: Option<String>,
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

#[derive(Debug, Serialize, Deserialize)]
struct RegisterOfferReq {
    secret_hash: String,
    ttl_secs: u64,
    seq: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct CancelOfferReq {
    secret_hash: String,
    seq: u64,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct OfferWaitResp {
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub serves: Option<bool>,
}

#[derive(Debug, Serialize, Deserialize)]
struct JoinChallengeReq {
    id: String,
    inviter: String,
    proof: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct JoinSubmitReq {
    inviter: String,
    secret: String,
    label: String,
    serves: bool,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct JoinSubmitResp {
    pub status: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct JoinWaitReq {
    inviter: String,
    secret: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct JoinWaitResp {
    pub status: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RegisterOfferOutcome {
    Registered,
    Superseded,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OfferWaitStatus {
    Open,
    Pending { id: EndpointId, label: String, serves: bool },
    Gone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinSubmitStatus {
    Pending,
    Admitted,
    Busy,
    Denied,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinWaitStatus {
    Pending,
    Admitted,
    Denied,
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

async fn read_head_bytes_allow_eof<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<(Vec<u8>, Vec<u8>)>> {
    let mut buf = Vec::with_capacity(1024);
    let mut chunk = [0u8; 1024];
    loop {
        if let Some(pos) = find_header_end(&buf) {
            let leftover = buf.split_off(pos);
            return Ok(Some((buf, leftover)));
        }
        if buf.len() >= MAX_HTTP_HEAD_BYTES {
            bail!("HTTP header exceeds {MAX_HTTP_HEAD_BYTES} bytes");
        }
        let n = reader.read(&mut chunk).await?;
        if n == 0 {
            if buf.is_empty() {
                return Ok(None);
            }
            bail!("unexpected EOF reading HTTP headers");
        }
        buf.extend_from_slice(&chunk[..n]);
    }
}

async fn read_head_bytes<R: AsyncRead + Unpin>(reader: &mut R) -> Result<(Vec<u8>, Vec<u8>)> {
    read_head_bytes_allow_eof(reader)
        .await?
        .ok_or_else(|| anyhow!("unexpected EOF reading HTTP headers"))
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
    keep_alive: bool,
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
    let mut keep_alive = false;
    for h in resp.headers.iter() {
        if h.name.eq_ignore_ascii_case("content-length") {
            content_length = String::from_utf8_lossy(h.value)
                .trim()
                .parse()
                .context("invalid Content-Length")?;
        } else if h.name.eq_ignore_ascii_case("connection") {
            keep_alive = String::from_utf8_lossy(h.value)
                .trim()
                .eq_ignore_ascii_case("keep-alive");
        }
    }
    if status == 101 {
        return Ok(ParsedResponse { status, body: Vec::new(), leftover, keep_alive: false });
    }
    let body = read_exact_body(reader, leftover, content_length).await?;
    Ok(ParsedResponse { status, body, leftover: Vec::new(), keep_alive })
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

    async fn fetch_challenge_by(
        &self,
        deadline: Instant,
    ) -> Result<(Vec<u8>, Option<tokio_rustls::client::TlsStream<TcpStream>>), ControlError> {
        let mut tls = self.connect_tls_by(deadline).await?;
        let req_body = serde_json::to_vec(&ChallengeReq { id: self.key.public().to_string() })
            .context("serializing challenge request")?;
        let req = format!(
            "POST /v1/auth/challenge HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n",
            self.host,
            self.port,
            req_body.len()
        );
        let rem = remaining_timeout(deadline, "challenge request")?;
        let resp = tokio::time::timeout(rem, async {
            tls.write_all(req.as_bytes()).await?;
            tls.write_all(&req_body).await?;
            tls.flush().await?;
            read_http_response(&mut tls).await
        })
        .await
        .map_err(|_| ControlError::Transport(anyhow!("challenge request timed out")))?
        .map_err(ControlError::Transport)?;
        match resp.status {
            200 => {
                let parsed: ChallengeResp = serde_json::from_slice(&resp.body)
                    .context("parsing challenge response")?;
                let bytes = HEXLOWER
                    .decode(parsed.challenge.as_bytes())
                    .context("decoding challenge hex")?;
                Ok((bytes, resp.keep_alive.then_some(tls)))
            }
            403 => Err(ControlError::Revoked(
                String::from_utf8_lossy(&resp.body).trim().to_string(),
            )),
            code => Err(ControlError::Transport(anyhow!(
                "challenge failed with HTTP {code}: {}",
                String::from_utf8_lossy(&resp.body).trim()
            ))),
        }
    }

    async fn signed_request_by(
        &self,
        reused_tls: Option<tokio_rustls::client::TlsStream<TcpStream>>,
        challenge: &[u8],
        method: &str,
        path_and_query: &str,
        body: &[u8],
        deadline: Instant,
        before_send: impl FnOnce() -> Result<()>,
    ) -> Result<(u16, Vec<u8>), ControlError> {
        let sig = self
            .key
            .sign(&auth_sign_message(challenge, method, path_and_query, body));
        let mut tls = match reused_tls {
            Some(tls) => tls,
            None => self.connect_tls_by(deadline).await?,
        };
        let req = format!(
            "{method} {path_and_query} HTTP/1.1\r\nHost: {}:{}\r\nX-Cterm-Id: {}\r\nX-Cterm-Challenge: {}\r\nX-Cterm-Sig: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            self.host,
            self.port,
            self.key.public(),
            HEXLOWER.encode(challenge),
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
        Ok((resp.status, resp.body))
    }

    async fn authed_request_by(
        &self,
        method: &str,
        path_and_query: &str,
        body: &[u8],
        deadline: Instant,
        before_send: impl FnOnce() -> Result<()>,
    ) -> Result<(u16, Vec<u8>), ControlError> {
        let (challenge, reused_tls) = self.fetch_challenge_by(deadline).await?;
        let (status, resp_body) = self
            .signed_request_by(reused_tls, &challenge, method, path_and_query, body, deadline, before_send)
            .await?;
        if status == 403 {
            return Err(ControlError::Revoked(
                String::from_utf8_lossy(&resp_body).trim().to_string(),
            ));
        }
        Ok((status, resp_body))
    }

    async fn fetch_join_challenge_by(
        &self,
        inviter: EndpointId,
        secret: &str,
        deadline: Instant,
    ) -> Result<Option<(Vec<u8>, Option<tokio_rustls::client::TlsStream<TcpStream>>)>, ControlError> {
        let mut tls = self.connect_tls_by(deadline).await?;
        let secret_hash = blake3::hash(secret.as_bytes());
        let proof = join_challenge_proof(&secret_hash, &self.key.public()).to_hex().to_string();
        let req_body = serde_json::to_vec(&JoinChallengeReq {
            id: self.key.public().to_string(),
            inviter: inviter.to_string(),
            proof,
        })
        .context("serializing join challenge request")?;
        let req = format!(
            "POST /v1/join/challenge HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n",
            self.host,
            self.port,
            req_body.len()
        );
        let rem = remaining_timeout(deadline, "join challenge request")?;
        let resp = tokio::time::timeout(rem, async {
            tls.write_all(req.as_bytes()).await?;
            tls.write_all(&req_body).await?;
            tls.flush().await?;
            read_http_response(&mut tls).await
        })
        .await
        .map_err(|_| ControlError::Transport(anyhow!("join challenge request timed out")))?
        .map_err(ControlError::Transport)?;
        match resp.status {
            200 => {
                let parsed: ChallengeResp = serde_json::from_slice(&resp.body)
                    .context("parsing join challenge response")?;
                let bytes = HEXLOWER
                    .decode(parsed.challenge.as_bytes())
                    .context("decoding join challenge hex")?;
                Ok(Some((bytes, resp.keep_alive.then_some(tls))))
            }
            404 => Ok(None),
            code => Err(ControlError::Transport(anyhow!(
                "join challenge failed with HTTP {code}: {}",
                String::from_utf8_lossy(&resp.body).trim()
            ))),
        }
    }

    async fn join_authed_request_by(
        &self,
        inviter: EndpointId,
        secret: &str,
        method: &str,
        path_and_query: &str,
        body: &[u8],
        deadline: Instant,
    ) -> Result<Option<Vec<u8>>, ControlError> {
        let Some((challenge, reused_tls)) =
            self.fetch_join_challenge_by(inviter, secret, deadline).await?
        else {
            return Ok(None);
        };
        let (status, resp_body) = self
            .signed_request_by(reused_tls, &challenge, method, path_and_query, body, deadline, || Ok(()))
            .await?;
        match status {
            200 => Ok(Some(resp_body)),
            403 => Err(ControlError::Revoked(
                String::from_utf8_lossy(&resp_body).trim().to_string(),
            )),
            code => Err(ControlError::Transport(anyhow!(
                "{method} {path_and_query} returned HTTP {code}: {}",
                String::from_utf8_lossy(&resp_body).trim()
            ))),
        }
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

    async fn paginate_log_from(
        &self,
        mut local: VerifiedSwarm,
        mut target_epoch: u64,
        target_tip_hash: &str,
        mut has_more: bool,
        deadline: Instant,
    ) -> Result<VerifiedSwarm, ControlError> {
        let mut target_tip_hash = target_tip_hash.to_string();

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

        Ok(local)
    }

    async fn catch_up_from(
        &self,
        state: &StateDir,
        mut local: VerifiedSwarm,
        initial_entries: Vec<SignedEntry>,
        target_epoch: u64,
        target_tip_hash: &str,
        has_more: bool,
        deadline: Instant,
    ) -> Result<VerifiedSwarm, ControlError> {
        let start_epoch = local.epoch;
        apply_entries_in_place(&mut local, &initial_entries)?;
        let local = self
            .paginate_log_from(local, target_epoch, target_tip_hash, has_more, deadline)
            .await?;

        // Fast path: unchanged epoch needs no lock or disk re-verification.
        if local.epoch == start_epoch {
            return Ok(local);
        }
        let persisted = save_state_swarm_monotonic(state, &local)?;
        Ok(persisted)
    }

    /// Member-authenticated full paginated fetch (`GET /v1/swarm/log?since=0`) returning a
    /// verified `VerifiedSwarm` without installing it to disk.
    pub async fn fetch_full_log(&self, timeout: Duration) -> Result<VerifiedSwarm, ControlError> {
        let deadline = Instant::now() + timeout;
        let path = "/v1/swarm/log?since=0";
        let (status, body) = self.authed_request_by("GET", path, b"", deadline, || Ok(())).await?;
        if status != 200 {
            return Err(ControlError::Transport(anyhow!(
                "GET {path} returned HTTP {status}: {}",
                String::from_utf8_lossy(&body).trim()
            )));
        }
        let resp: LogResp = serde_json::from_slice(&body).context("parsing log response")?;
        if resp.entries.is_empty() {
            return Err(ControlError::Transport(anyhow!("relay returned empty swarm log")));
        }
        let initial_bytes = swarm::serialize_log(&resp.entries)?;
        let initial = swarm::verify_log(&initial_bytes, None).context("verifying initial swarm log")?;
        self.paginate_log_from(initial, resp.epoch, &resp.tip_hash, resp.has_more, deadline)
            .await
    }

    pub async fn pull(
        &self,
        state: &StateDir,
        timeout: Duration,
    ) -> Result<VerifiedSwarm, ControlError> {
        self.pull_with_relay_version(state, timeout).await.map(|(verified, _)| verified)
    }

    pub async fn pull_with_relay_version(
        &self,
        state: &StateDir,
        timeout: Duration,
    ) -> Result<(VerifiedSwarm, Option<String>), ControlError> {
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
        let relay_version = resp.relay_version;
        let verified = self
            .catch_up_from(state, local, resp.entries, resp.epoch, &resp.tip_hash, resp.has_more, deadline)
            .await?;
        Ok((verified, relay_version))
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
        build: impl FnMut(&VerifiedSwarm) -> Result<Option<SignedEntry>>,
        before_submit: impl FnMut(&VerifiedSwarm) -> Result<()>,
    ) -> Result<VerifiedSwarm, ControlError> {
        self.commit_with_rebase_inner(state, timeout, None, build, before_submit)
            .await
    }

    /// Commits a join admission fenced atomically on the relay against `(offer_hash, offer_joiner)`.
    /// Returns `Err(ControlError::OfferGone)` (`410 Gone`) if the offer is no longer active or
    /// pending for `offer_joiner`.
    pub async fn commit_join_admission(
        &self,
        state: &StateDir,
        timeout: Duration,
        offer_hash: &str,
        offer_joiner: EndpointId,
        build: impl FnMut(&VerifiedSwarm) -> Result<Option<SignedEntry>>,
        before_submit: impl FnMut(&VerifiedSwarm) -> Result<()>,
    ) -> Result<VerifiedSwarm, ControlError> {
        self.commit_with_rebase_inner(
            state,
            timeout,
            Some((offer_hash, offer_joiner)),
            build,
            before_submit,
        )
        .await
    }

    async fn commit_with_rebase_inner(
        &self,
        state: &StateDir,
        timeout: Duration,
        offer_fence: Option<(&str, EndpointId)>,
        mut build: impl FnMut(&VerifiedSwarm) -> Result<Option<SignedEntry>>,
        mut before_submit: impl FnMut(&VerifiedSwarm) -> Result<()>,
    ) -> Result<VerifiedSwarm, ControlError> {
        let deadline = Instant::now() + timeout;
        let path = match offer_fence {
            Some((hash, joiner)) => {
                format!("/v1/swarm/commit?offer_hash={hash}&offer_joiner={joiner}")
            }
            None => "/v1/swarm/commit".to_string(),
        };
        for _ in 0..16 {
            let local = load_state_swarm(state)?
                .ok_or_else(|| anyhow!("swarm mode is not enabled on this machine"))?;
            let Some(entry) = build(&local)? else {
                return Ok(local);
            };
            let body = serde_json::to_vec(&entry).context("serializing commit entry")?;
            let (status, resp_body) = self
                .authed_request_by("POST", &path, &body, deadline, || before_submit(&local))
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
                410 => return Err(ControlError::OfferGone),
                code => {
                    return Err(ControlError::Transport(anyhow!(
                        "POST {path} returned HTTP {code}: {}",
                        String::from_utf8_lossy(&resp_body).trim()
                    )));
                }
            }
        }
        Err(ControlError::Transport(anyhow!("commit exceeded max conflict retries")))
    }

    pub async fn register_join_offer(
        &self,
        secret_hash: &str,
        ttl: Duration,
        seq: u64,
        timeout: Duration,
    ) -> Result<RegisterOfferOutcome, ControlError> {
        let deadline = Instant::now() + timeout;
        let body = serde_json::to_vec(&RegisterOfferReq {
            secret_hash: secret_hash.to_string(),
            ttl_secs: ttl.as_secs(),
            seq,
        })
        .context("serializing register offer request")?;
        let (status, resp_body) = self
            .authed_request_by("POST", "/v1/join/offer", &body, deadline, || Ok(()))
            .await?;
        match status {
            200 => Ok(RegisterOfferOutcome::Registered),
            409 => Ok(RegisterOfferOutcome::Superseded),
            code => Err(ControlError::Transport(anyhow!(
                "POST /v1/join/offer returned HTTP {code}: {}",
                String::from_utf8_lossy(&resp_body).trim()
            ))),
        }
    }

    pub async fn cancel_join_offer(
        &self,
        secret_hash: &str,
        seq: u64,
        timeout: Duration,
    ) -> Result<(), ControlError> {
        let deadline = Instant::now() + timeout;
        let body = serde_json::to_vec(&CancelOfferReq {
            secret_hash: secret_hash.to_string(),
            seq,
        })
        .context("serializing cancel offer request")?;
        let (status, resp_body) = self
            .authed_request_by("DELETE", "/v1/join/offer", &body, deadline, || Ok(()))
            .await?;
        match status {
            200 => Ok(()),
            code => Err(ControlError::Transport(anyhow!(
                "DELETE /v1/join/offer returned HTTP {code}: {}",
                String::from_utf8_lossy(&resp_body).trim()
            ))),
        }
    }

    pub async fn wait_join_offer(
        &self,
        secret_hash: &str,
        timeout: Duration,
    ) -> Result<OfferWaitStatus, ControlError> {
        let deadline = Instant::now() + timeout;
        let path = format!("/v1/join/offer/wait?secret_hash={secret_hash}");
        let (status, resp_body) = self
            .authed_request_by("GET", &path, b"", deadline, || Ok(()))
            .await?;
        if status != 200 {
            return Err(ControlError::Transport(anyhow!(
                "GET {path} returned HTTP {status}: {}",
                String::from_utf8_lossy(&resp_body).trim()
            )));
        }
        let resp: OfferWaitResp =
            serde_json::from_slice(&resp_body).context("parsing offer wait response")?;
        match resp.status.as_str() {
            "open" => Ok(OfferWaitStatus::Open),
            "pending" => {
                let id_str = resp.id.ok_or_else(|| anyhow!("missing id in pending offer"))?;
                let id = id_str.parse::<EndpointId>().context("bad pending joiner id")?;
                let label = resp.label.unwrap_or_default();
                let serves = resp.serves.unwrap_or(false);
                Ok(OfferWaitStatus::Pending { id, label, serves })
            }
            "gone" => Ok(OfferWaitStatus::Gone),
            other => Err(ControlError::Transport(anyhow!(
                "unexpected offer wait status: {other:?}"
            ))),
        }
    }

    pub async fn submit_join_request(
        &self,
        inviter: EndpointId,
        secret: &str,
        label: &str,
        serves: bool,
        timeout: Duration,
    ) -> Result<JoinSubmitStatus, ControlError> {
        let deadline = Instant::now() + timeout;
        let body = serde_json::to_vec(&JoinSubmitReq {
            inviter: inviter.to_string(),
            secret: secret.to_string(),
            label: label.to_string(),
            serves,
        })
        .context("serializing join submit request")?;
        let Some(resp_body) = self
            .join_authed_request_by(inviter, secret, "POST", "/v1/join/request", &body, deadline)
            .await?
        else {
            return Ok(JoinSubmitStatus::Denied);
        };
        let resp: JoinSubmitResp =
            serde_json::from_slice(&resp_body).context("parsing join submit response")?;
        match resp.status.as_str() {
            "pending" => Ok(JoinSubmitStatus::Pending),
            "admitted" => Ok(JoinSubmitStatus::Admitted),
            "busy" => Ok(JoinSubmitStatus::Busy),
            "denied" => Ok(JoinSubmitStatus::Denied),
            other => Err(ControlError::Transport(anyhow!(
                "unexpected join submit status: {other:?}"
            ))),
        }
    }

    pub async fn wait_join_request(
        &self,
        inviter: EndpointId,
        secret: &str,
        timeout: Duration,
    ) -> Result<JoinWaitStatus, ControlError> {
        let deadline = Instant::now() + timeout;
        let body = serde_json::to_vec(&JoinWaitReq {
            inviter: inviter.to_string(),
            secret: secret.to_string(),
        })
        .context("serializing join wait request")?;
        let Some(resp_body) = self
            .join_authed_request_by(inviter, secret, "POST", "/v1/join/wait", &body, deadline)
            .await?
        else {
            return Ok(JoinWaitStatus::Denied);
        };
        let resp: JoinWaitResp =
            serde_json::from_slice(&resp_body).context("parsing join wait response")?;
        match resp.status.as_str() {
            "pending" => Ok(JoinWaitStatus::Pending),
            "admitted" => Ok(JoinWaitStatus::Admitted),
            "denied" => Ok(JoinWaitStatus::Denied),
            other => Err(ControlError::Transport(anyhow!(
                "unexpected join wait status: {other:?}"
            ))),
        }
    }

    async fn open_watch(
        &self,
        since: u64,
        timeout: Duration,
    ) -> Result<(tokio_rustls::client::TlsStream<TcpStream>, Vec<u8>), ControlError> {
        let deadline = Instant::now() + timeout;
        let path_and_query = format!("/v1/swarm/watch?since={since}");
        let (challenge, reused_tls) = self.fetch_challenge_by(deadline).await?;
        let sig = self
            .key
            .sign(&auth_sign_message(&challenge, "GET", &path_and_query, b""));
        let mut tls = match reused_tls {
            Some(tls) => tls,
            None => self.connect_tls_by(deadline).await?,
        };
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
    /// Emitted when a watch connection after the initial one completes its first verified
    /// heartbeat (e.g. after system wake, network switch, or relay restart).
    Reconnected,
    LeaseValid,
    Revoked(RevokeReason),
}

pub struct LeaseWatcherHandle {
    task: JoinHandle<()>,
    wake_tx: tokio::sync::watch::Sender<u64>,
}

impl LeaseWatcherHandle {
    /// Interrupts any active watch socket or reconnect backoff and forces an immediate reconnect
    /// (for example right after the machine wakes from sleep).
    pub fn notify_wake(&self) {
        self.wake_tx.send_modify(|seq| *seq = seq.wrapping_add(1));
    }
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
    let (wake_tx, mut wake_rx) = tokio::sync::watch::channel::<u64>(0);
    let task = tokio::spawn(async move {
        let mut lease_expires = initial_lease_start.unwrap_or_else(Instant::now) + lease.ttl;
        let mut lease_expired_emitted = false;
        let mut backoff = Duration::from_millis(100);
        let mut last_published_epoch: u64 = 0;
        let mut has_connected_once = false;

        loop {
            // Snapshot wake generation before this attempt so a wake that already triggered this
            // iteration does not cancel the fresh connect attempt.
            let _ = wake_rx.borrow_and_update();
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

            // Connect to watch, racing against the independent monotonic lease deadline and wake.
            // Cap per-attempt connect timeout to 5s so a blackholed SYN on a stale IP after wake
            // or DHCP change fails fast and retries instead of burning the full 30s lease TTL.
            let connect_timeout = lease.ttl.min(Duration::from_secs(5));
            let mut woken_during_connect = false;
            let connect_res = {
                let fut = client.open_watch(local.epoch, connect_timeout);
                tokio::pin!(fut);
                loop {
                    if !lease_expired_emitted {
                        let deadline = tokio::time::Instant::from_std(lease_expires);
                        tokio::select! {
                            res = &mut fut => break res,
                            _ = wake_rx.changed() => {
                                woken_during_connect = true;
                                break Err(ControlError::Transport(anyhow!("interrupted by system wake")));
                            }
                            _ = tokio::time::sleep_until(deadline) => {
                                lease_expired_emitted = true;
                                on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                                    "relay control lease expired during reconnect".into()
                                )));
                            }
                        }
                    } else {
                        tokio::select! {
                            res = &mut fut => break res,
                            _ = wake_rx.changed() => {
                                woken_during_connect = true;
                                break Err(ControlError::Transport(anyhow!("interrupted by system wake")));
                            }
                        }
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
                Err(_) if woken_during_connect => {
                    backoff = Duration::from_millis(100);
                    continue;
                }
                Err(_) => {
                    let mut woken = false;
                    if !lease_expired_emitted {
                        let deadline = tokio::time::Instant::from_std(lease_expires);
                        tokio::select! {
                            _ = tokio::time::sleep(backoff) => {}
                            _ = wake_rx.changed() => { woken = true; }
                            _ = tokio::time::sleep_until(deadline) => {
                                lease_expired_emitted = true;
                                on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                                    "relay control lease expired".into()
                                )));
                            }
                        }
                    } else {
                        tokio::select! {
                            _ = tokio::time::sleep(backoff) => {}
                            _ = wake_rx.changed() => { woken = true; }
                        }
                    }
                    backoff = if woken {
                        Duration::from_millis(100)
                    } else {
                        (backoff * 2).min(Duration::from_secs(2))
                    };
                    continue;
                }
            };

            // Full-duplex NDJSON watch loop.
            let (read_half, mut write_half) = tokio::io::split(tls);
            let mut reader = BufReader::new(std::io::Cursor::new(leftover).chain(read_half));
            let mut line_buf = Vec::new();
            let mut current = local;
            let mut pending_ping: Option<(String, Instant)> = None;
            let mut ping_deadline: Option<tokio::time::Instant> = None;
            let ping_timeout = (lease.ttl / 3)
                .min(Duration::from_secs(5))
                .max(Duration::from_millis(50));
            let mut next_ping_at = tokio::time::Instant::now(); // immediate ping to verify tip & renew lease
            let mut emitted_reconnected = false;

            let should_stop = loop {
                let lease_sleep = async {
                    if lease_expired_emitted {
                        std::future::pending::<()>().await;
                    } else {
                        tokio::time::sleep_until(tokio::time::Instant::from_std(lease_expires))
                            .await;
                    }
                };
                let ping_sleep = async {
                    match ping_deadline {
                        Some(d) => tokio::time::sleep_until(d).await,
                        None => std::future::pending::<()>().await,
                    }
                };
                tokio::select! {
                    biased;
                    _ = lease_sleep => {
                        lease_expired_emitted = true;
                        on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                            "relay control heartbeat lease expired".into()
                        )));
                        // Drop the stalled TCP socket and reconnect instead of remaining wedged.
                        break false;
                    }
                    _ = wake_rx.changed() => {
                        // System woke from sleep: drop the pre-sleep socket and reconnect immediately.
                        break false;
                    }
                    _ = ping_sleep => {
                        // No Pong arrived within ping_timeout: drop half-open socket and reconnect
                        // before the full lease TTL expires.
                        break false;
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
                        let write_ok = tokio::select! {
                            biased;
                            _ = async {
                                if lease_expired_emitted {
                                    std::future::pending::<()>().await;
                                } else {
                                    tokio::time::sleep_until(tokio::time::Instant::from_std(lease_expires)).await;
                                }
                            } => {
                                lease_expired_emitted = true;
                                on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                                    "relay control heartbeat lease expired during ping write".into()
                                )));
                                false
                            }
                            _ = wake_rx.changed() => false,
                            _ = tokio::time::sleep(ping_timeout) => false,
                            res = async {
                                write_half.write_all(line.as_bytes()).await?;
                                write_half.flush().await
                            } => res.is_ok(),
                        };
                        if !write_ok {
                            break false;
                        }
                        pending_ping = Some((nonce, sent_at));
                        ping_deadline = Some(tokio::time::Instant::now() + ping_timeout);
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
                                    if Instant::now() >= sent_at + lease.ttl {
                                        // Stale Pong arrived after its lease window already elapsed.
                                        if !lease_expired_emitted {
                                            lease_expired_emitted = true;
                                            on_event(LeaseEvent::Revoked(RevokeReason::LeaseExpired(
                                                "relay control heartbeat pong exceeded lease ttl".into()
                                            )));
                                        }
                                        break false;
                                    }
                                    ping_deadline = None;
                                    lease_expires = sent_at + lease.ttl;
                                    lease_expired_emitted = false;
                                    if has_connected_once && !emitted_reconnected {
                                        on_event(LeaseEvent::Reconnected);
                                    }
                                    has_connected_once = true;
                                    emitted_reconnected = true;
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
    LeaseWatcherHandle { task, wake_tx }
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
    pub(super) const MAX_ACTIVE_OFFERS: usize = 64;
    const MAX_ACTIVE_JOIN_SUBMITS: usize = 32;
    const MAX_ACTIVE_JOIN_WAITS: usize = 64;
    pub(super) const MAX_PENDING_JOIN_CHALLENGES: usize = 256;
    const MAX_JOIN_CHALLENGES_PER_ID: usize = 8;
    const MAX_OFFER_TTL: Duration = Duration::from_secs(600);
    const PENDING_APPROVAL_TTL: Duration = Duration::from_secs(60);
    const JOIN_WAIT_POLL_TIMEOUT: Duration = Duration::from_secs(20);
    const JOIN_MAX_FAILURES: u32 = 5;
    const JOIN_FAILURE_BACKOFF: Duration = Duration::from_millis(500);
    const MAX_PREAUTH_CONNECTIONS: usize = 64;
    const MAX_ACTIVE_WATCHES: usize = 128;
    const PREAUTH_IO_TIMEOUT: Duration = Duration::from_secs(10);
    const WATCH_WRITE_TIMEOUT: Duration = Duration::from_secs(10);
    const WATCH_IDLE_TIMEOUT: Duration = Duration::from_secs(90);
    const WATCH_CATCHUP_BATCH: usize = 64;

    #[derive(Debug, Clone)]
    struct PendingJoiner {
        id: EndpointId,
        label: String,
        serves: bool,
        deadline: Instant,
    }

    #[derive(Debug, Clone)]
    enum RelayOfferState {
        Open,
        Pending(PendingJoiner),
        Admitted(EndpointId),
    }

    #[derive(Debug, Clone)]
    struct RelayOffer {
        secret_hash: blake3::Hash,
        seq: u64,
        expires: Instant,
        failures: u32,
        state: RelayOfferState,
    }

    #[derive(Default)]
    struct OfferTable {
        offers: HashMap<EndpointId, RelayOffer>,
        high_seq: HashMap<EndpointId, u64>,
    }

    impl OfferTable {
        fn prune(&mut self, now: Instant) {
            self.offers.retain(|_, o| {
                o.expires > now
                    && !matches!(&o.state, RelayOfferState::Pending(p) if now >= p.deadline)
            });
        }
    }

    #[derive(Debug, Clone, Copy)]
    struct JoinChallengeEntry {
        joiner: EndpointId,
        inviter: EndpointId,
        offer_seq: u64,
        issued_at: Instant,
    }

    struct RelaySwarmInner {
        state: Option<VerifiedSwarm>,
        tx: broadcast::Sender<(u64, SignedEntry)>,
    }

    pub struct RelaySwarmStore {
        dir: PathBuf,
        inner: RwLock<RelaySwarmInner>,
        challenges: Mutex<HashMap<String, (EndpointId, Instant)>>,
        join_challenges: Mutex<HashMap<String, JoinChallengeEntry>>,
        offers: Mutex<OfferTable>,
        join_notify: Notify,
        pending_approval_ttl: Duration,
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
        OfferGone,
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
                join_challenges: Mutex::new(HashMap::new()),
                offers: Mutex::new(OfferTable::default()),
                join_notify: Notify::new(),
                pending_approval_ttl: PENDING_APPROVAL_TTL,
                batch_byte_budget,
                relay_admissions: RelayAdmissions::default(),
                watch_revocations: Notify::new(),
            })
        }

        pub fn with_pending_approval_ttl(mut self, ttl: Duration) -> Self {
            self.pending_approval_ttl = ttl;
            self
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

        pub fn has_active_offer_for(&self, inviter: &EndpointId) -> bool {
            let mut table = self.offers.lock().expect("offers lock");
            table.prune(Instant::now());
            table.offers.contains_key(inviter)
        }

        pub fn has_active_offer_matching(
            &self,
            inviter: &EndpointId,
            joiner: &EndpointId,
            proof: &blake3::Hash,
        ) -> Option<u64> {
            let mut table = self.offers.lock().expect("offers lock");
            table.prune(Instant::now());
            table
                .offers
                .get(inviter)
                .filter(|o| join_challenge_proof(&o.secret_hash, joiner) == *proof)
                .map(|o| o.seq)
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

        fn issue_challenge_in(
            challenges: &Mutex<HashMap<String, (EndpointId, Instant)>>,
            id: EndpointId,
            per_id_cap: usize,
            global_cap: usize,
        ) -> Result<String> {
            let challenge = random_hex(32)?;
            let mut map = challenges.lock().expect("challenge lock");
            let now = Instant::now();
            map.retain(|_, (_, at)| now.duration_since(*at) <= CHALLENGE_TTL);

            // Enforce per-EndpointId cap by evicting the oldest pending challenge(s) for `id`,
            // so flooding one known public key cannot exhaust the global table for other members.
            let id_count = map.values().filter(|(entry_id, _)| *entry_id == id).count();
            if id_count >= per_id_cap
                && let Some(oldest_key) = map
                    .iter()
                    .filter(|(_, (entry_id, _))| *entry_id == id)
                    .min_by_key(|(_, (_, at))| *at)
                    .map(|(k, _)| k.clone())
            {
                map.remove(&oldest_key);
            }

            if map.len() >= global_cap {
                bail!("too many pending auth challenges");
            }
            map.insert(challenge.clone(), (id, now));
            Ok(challenge)
        }

        pub fn issue_challenge(&self, id: EndpointId) -> Result<String> {
            Self::issue_challenge_in(
                &self.challenges,
                id,
                MAX_CHALLENGES_PER_ID,
                MAX_PENDING_CHALLENGES,
            )
        }

        pub fn issue_join_challenge(
            &self,
            joiner: EndpointId,
            inviter: EndpointId,
            offer_seq: u64,
        ) -> Result<String> {
            let challenge = random_hex(32)?;
            let mut map = self.join_challenges.lock().expect("join challenge lock");
            let now = Instant::now();
            map.retain(|_, entry| now.duration_since(entry.issued_at) <= CHALLENGE_TTL);

            let id_count = map.values().filter(|entry| entry.joiner == joiner).count();
            if id_count >= MAX_JOIN_CHALLENGES_PER_ID
                && let Some(oldest_key) = map
                    .iter()
                    .filter(|(_, entry)| entry.joiner == joiner)
                    .min_by_key(|(_, entry)| entry.issued_at)
                    .map(|(k, _)| k.clone())
            {
                map.remove(&oldest_key);
            }

            if map.len() >= MAX_PENDING_JOIN_CHALLENGES {
                bail!("too many pending join challenges");
            }
            map.insert(
                challenge.clone(),
                JoinChallengeEntry { joiner, inviter, offer_seq, issued_at: now },
            );
            Ok(challenge)
        }

        fn verify_signature_with<T>(
            headers: &HashMap<String, String>,
            method: &str,
            path_and_query: &str,
            body: &[u8],
            consume: impl FnOnce(&str) -> Option<(EndpointId, Instant, T)>,
        ) -> Result<(EndpointId, T), AuthError> {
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
            let (issued_id, issued_at, extra) = consume(challenge_hex).ok_or_else(|| {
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
            Ok((id, extra))
        }

        pub async fn verify_auth(
            &self,
            headers: &HashMap<String, String>,
            method: &str,
            path_and_query: &str,
            body: &[u8],
        ) -> Result<EndpointId, AuthError> {
            let (id, ()) =
                Self::verify_signature_with(headers, method, path_and_query, body, |ch| {
                    let mut map = self.challenges.lock().expect("challenge lock");
                    map.remove(ch).map(|(issued_id, issued_at)| (issued_id, issued_at, ()))
                })?;
            if !self.is_initialized().await.unwrap_or(false) {
                return Err(AuthError::Retryable(503, "swarm not yet initialized on relay".into()));
            }
            match self.is_active_member(&id).await {
                Ok(true) => Ok(id),
                Ok(false) => Err(AuthError::NotMember("not an active swarm member".into())),
                Err(err) => Err(AuthError::Retryable(503, format!("swarm state unavailable: {err:#}"))),
            }
        }

        pub async fn verify_join_auth(
            &self,
            headers: &HashMap<String, String>,
            method: &str,
            path_and_query: &str,
            body: &[u8],
        ) -> Result<(EndpointId, EndpointId, u64), AuthError> {
            let (id, (inviter, offer_seq)) =
                Self::verify_signature_with(headers, method, path_and_query, body, |ch| {
                    let mut map = self.join_challenges.lock().expect("join challenge lock");
                    map.remove(ch)
                        .map(|e| (e.joiner, e.issued_at, (e.inviter, e.offer_seq)))
                })?;
            if !self.is_initialized().await.unwrap_or(false) {
                return Err(AuthError::Retryable(503, "swarm not yet initialized on relay".into()));
            }
            Ok((id, inviter, offer_seq))
        }

        pub async fn register_offer(
            &self,
            caller: EndpointId,
            secret_hash: blake3::Hash,
            ttl: Duration,
            seq: u64,
        ) -> Result<(), (u16, String)> {
            if let Err(err) = self.reload_if_needed().await {
                return Err((503, format!("swarm state unavailable: {err:#}")));
            }
            // Global lock order: inner -> offers.
            let guard = self.inner.read().await;
            if !guard.state.as_ref().is_some_and(|s| s.is_admin(&caller)) {
                return Err((403, "caller is not an active admin".into()));
            }
            let mut table = self.offers.lock().expect("offers lock");
            let now = Instant::now();
            table.prune(now);
            if table.high_seq.get(&caller).is_some_and(|&hi| seq <= hi) {
                return Err((409, "stale offer sequence".into()));
            }
            if !table.offers.contains_key(&caller) && table.offers.len() >= MAX_ACTIVE_OFFERS {
                return Err((429, "too many active join offers".into()));
            }
            let clamped_ttl = ttl.min(MAX_OFFER_TTL);
            table.high_seq.insert(caller, seq);
            table.offers.insert(
                caller,
                RelayOffer {
                    secret_hash,
                    seq,
                    expires: now + clamped_ttl,
                    failures: 0,
                    state: RelayOfferState::Open,
                },
            );
            drop(table);
            drop(guard);
            self.join_notify.notify_waiters();
            Ok(())
        }

        pub async fn cancel_offer(
            &self,
            caller: EndpointId,
            secret_hash: blake3::Hash,
            seq: u64,
        ) -> Result<(), (u16, String)> {
            if let Err(err) = self.reload_if_needed().await {
                return Err((503, format!("swarm state unavailable: {err:#}")));
            }
            // Global lock order: inner -> offers.
            let guard = self.inner.read().await;
            if !guard.state.as_ref().is_some_and(|s| s.is_admin(&caller)) {
                return Err((403, "caller is not an active admin".into()));
            }
            let mut table = self.offers.lock().expect("offers lock");
            table.prune(Instant::now());
            let entry = table.high_seq.entry(caller).or_insert(0);
            *entry = (*entry).max(seq);
            if table
                .offers
                .get(&caller)
                .is_some_and(|o| o.secret_hash == secret_hash || o.seq <= seq)
            {
                table.offers.remove(&caller);
            }
            drop(table);
            drop(guard);
            self.join_notify.notify_waiters();
            Ok(())
        }

        pub async fn wait_offer(
            &self,
            caller: EndpointId,
            secret_hash: blake3::Hash,
        ) -> Result<OfferWaitResp, (u16, String)> {
            let deadline = tokio::time::Instant::now() + JOIN_WAIT_POLL_TIMEOUT;
            loop {
                let notified = self.join_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();

                if let Err(err) = self.reload_if_needed().await {
                    return Err((503, format!("swarm state unavailable: {err:#}")));
                }
                let wait_until = {
                    // Global lock order: inner -> offers.
                    let guard = self.inner.read().await;
                    if !guard.state.as_ref().is_some_and(|s| s.is_admin(&caller)) {
                        return Err((403, "caller is not an active admin".into()));
                    }
                    let mut table = self.offers.lock().expect("offers lock");
                    let now = Instant::now();
                    table.prune(now);
                    match table.offers.get(&caller) {
                        Some(o) if o.secret_hash == secret_hash => match &o.state {
                            RelayOfferState::Open => {
                                deadline.min(tokio::time::Instant::from_std(o.expires))
                            }
                            RelayOfferState::Pending(p) => {
                                return Ok(OfferWaitResp {
                                    status: "pending".into(),
                                    id: Some(p.id.to_string()),
                                    label: Some(p.label.clone()),
                                    serves: Some(p.serves),
                                });
                            }
                            RelayOfferState::Admitted(_) => {
                                return Ok(OfferWaitResp {
                                    status: "gone".into(),
                                    id: None,
                                    label: None,
                                    serves: None,
                                });
                            }
                        },
                        _ => {
                            return Ok(OfferWaitResp {
                                status: "gone".into(),
                                id: None,
                                label: None,
                                serves: None,
                            });
                        }
                    }
                };

                tokio::select! {
                    _ = notified => continue,
                    _ = tokio::time::sleep_until(wait_until) => {
                        if wait_until < deadline {
                            continue;
                        }
                        return Ok(OfferWaitResp {
                            status: "open".into(),
                            id: None,
                            label: None,
                            serves: None,
                        });
                    }
                }
            }
        }

        pub async fn submit_join(
            &self,
            joiner: EndpointId,
            inviter: EndpointId,
            secret: &str,
            label: &str,
            serves: bool,
        ) -> JoinSubmitResp {
            self.submit_join_with_seq(joiner, inviter, None, secret, label, serves)
                .await
                .unwrap_or(JoinSubmitResp { status: "denied".into() })
        }

        pub async fn submit_join_with_seq(
            &self,
            joiner: EndpointId,
            inviter: EndpointId,
            expected_seq: Option<u64>,
            secret: &str,
            label: &str,
            serves: bool,
        ) -> Result<JoinSubmitResp, (u16, String)> {
            let candidate_hash = blake3::hash(secret.as_bytes());
            enum Action {
                Reply(&'static str),
                BackoffDenied,
                CheckMember,
                SeqMismatch,
            }
            let action = {
                let mut table = self.offers.lock().expect("offers lock");
                let now = Instant::now();
                table.prune(now);
                match table.offers.get_mut(&inviter) {
                    None => Action::Reply("denied"),
                    Some(offer) => {
                        if expected_seq.is_some_and(|seq| offer.seq != seq) {
                            Action::SeqMismatch
                        } else if offer.secret_hash != candidate_hash {
                            if matches!(offer.state, RelayOfferState::Open) {
                                offer.failures += 1;
                                if offer.failures >= JOIN_MAX_FAILURES {
                                    table.offers.remove(&inviter);
                                    self.join_notify.notify_waiters();
                                }
                            }
                            Action::BackoffDenied
                        } else {
                            match &offer.state {
                                RelayOfferState::Open => {
                                    let pending_deadline =
                                        (now + self.pending_approval_ttl).min(offer.expires);
                                    offer.state = RelayOfferState::Pending(PendingJoiner {
                                        id: joiner,
                                        label: crate::state::sanitize_label(label),
                                        serves,
                                        deadline: pending_deadline,
                                    });
                                    self.join_notify.notify_waiters();
                                    Action::Reply("pending")
                                }
                                RelayOfferState::Pending(p) => {
                                    if p.id == joiner {
                                        Action::Reply("pending")
                                    } else {
                                        Action::Reply("busy")
                                    }
                                }
                                RelayOfferState::Admitted(id) => {
                                    if *id == joiner {
                                        Action::CheckMember
                                    } else {
                                        Action::Reply("denied")
                                    }
                                }
                            }
                        }
                    }
                }
            };
            match action {
                Action::SeqMismatch => Err((401, "challenge offer sequence mismatch".into())),
                Action::Reply(s) => Ok(JoinSubmitResp { status: s.into() }),
                Action::BackoffDenied => {
                    tokio::time::sleep(JOIN_FAILURE_BACKOFF).await;
                    Ok(JoinSubmitResp { status: "denied".into() })
                }
                Action::CheckMember => {
                    let active = self.is_active_member(&joiner).await.unwrap_or(false);
                    Ok(JoinSubmitResp { status: if active { "admitted" } else { "denied" }.into() })
                }
            }
        }

        pub async fn wait_join(
            &self,
            joiner: EndpointId,
            inviter: EndpointId,
            secret: &str,
        ) -> JoinWaitResp {
            self.wait_join_with_seq(joiner, inviter, None, secret)
                .await
                .unwrap_or(JoinWaitResp { status: "denied".into() })
        }

        pub async fn wait_join_with_seq(
            &self,
            joiner: EndpointId,
            inviter: EndpointId,
            expected_seq: Option<u64>,
            secret: &str,
        ) -> Result<JoinWaitResp, (u16, String)> {
            let candidate_hash = blake3::hash(secret.as_bytes());
            let deadline = tokio::time::Instant::now() + JOIN_WAIT_POLL_TIMEOUT;
            loop {
                let notified = self.join_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();

                enum Step {
                    Wait(tokio::time::Instant),
                    CheckMember,
                    Denied,
                    SeqMismatch,
                }
                let step = {
                    let mut table = self.offers.lock().expect("offers lock");
                    let now = Instant::now();
                    table.prune(now);
                    match table.offers.get(&inviter) {
                        None => Step::Denied,
                        Some(offer) if expected_seq.is_some_and(|seq| offer.seq != seq) => {
                            Step::SeqMismatch
                        }
                        Some(offer) => {
                            // Match offer.state against joiner BEFORE comparing secret_hash so
                            // wait_join never acts as a secret oracle on Open or foreign offers.
                            match &offer.state {
                                RelayOfferState::Pending(p) if p.id == joiner => {
                                    if offer.secret_hash != candidate_hash {
                                        Step::Denied
                                    } else {
                                        let cutoff = p.deadline.min(offer.expires);
                                        Step::Wait(
                                            deadline.min(tokio::time::Instant::from_std(cutoff)),
                                        )
                                    }
                                }
                                RelayOfferState::Admitted(id) if *id == joiner => {
                                    if offer.secret_hash != candidate_hash {
                                        Step::Denied
                                    } else {
                                        Step::CheckMember
                                    }
                                }
                                _ => Step::Denied,
                            }
                        }
                    }
                };

                match step {
                    Step::SeqMismatch => return Err((401, "challenge offer sequence mismatch".into())),
                    Step::Denied => return Ok(JoinWaitResp { status: "denied".into() }),
                    Step::CheckMember => {
                        let active = self.is_active_member(&joiner).await.unwrap_or(false);
                        return Ok(JoinWaitResp {
                            status: if active { "admitted" } else { "denied" }.into(),
                        });
                    }
                    Step::Wait(wait_until) => {
                        tokio::select! {
                            _ = notified => continue,
                            _ = tokio::time::sleep_until(wait_until) => {
                                if wait_until < deadline {
                                    continue;
                                }
                                return Ok(JoinWaitResp { status: "pending".into() });
                            }
                        }
                    }
                }
            }
        }

        pub async fn commit_entry(
            &self,
            caller: EndpointId,
            entry: SignedEntry,
            offer_fence: Option<(blake3::Hash, EndpointId)>,
        ) -> Result<CommitOutcome> {
            self.reload_if_needed().await?;
            let mut guard = self.inner.write().await;
            let Some(current) = guard.state.as_ref() else {
                return Ok(CommitOutcome::Forbidden("swarm not initialized".into()));
            };
            if !current.is_admin(&caller) {
                return Ok(CommitOutcome::Forbidden("caller is not an active admin".into()));
            }
            if let Some((expected_hash, expected_joiner)) = offer_fence {
                // Global lock order: inner -> offers.
                let mut table = self.offers.lock().expect("offers lock");
                let now = Instant::now();
                table.prune(now);
                let valid = table.offers.get(&caller).is_some_and(|o| {
                    o.expires > now
                        && o.secret_hash == expected_hash
                        && matches!(&o.state, RelayOfferState::Pending(p) if p.id == expected_joiner && p.deadline > now)
                });
                if !valid {
                    return Ok(CommitOutcome::OfferGone);
                }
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
            {
                // Global lock order: inner -> offers.
                let mut table = self.offers.lock().expect("offers lock");
                if let Some(offer) = table.offers.get_mut(&caller)
                    && let RelayOfferState::Pending(p) = &offer.state
                    && next.is_member(&p.id)
                {
                    offer.state = RelayOfferState::Admitted(p.id);
                }
                table.offers.retain(|id, _| next.is_admin(id));
                table.high_seq.retain(|id, _| next.is_admin(id));
            }
            self.join_notify.notify_waiters();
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
        spawn_control_server_with_join_wait_cap(listen, tls, store, MAX_ACTIVE_JOIN_WAITS).await
    }

    pub(super) async fn spawn_control_server_with_join_wait_cap(
        listen: SocketAddr,
        tls: rustls::ServerConfig,
        store: Arc<RelaySwarmStore>,
        max_join_waits: usize,
    ) -> Result<(SocketAddr, tokio::sync::watch::Sender<bool>, JoinHandle<()>)> {
        let listener = TcpListener::bind(listen)
            .await
            .with_context(|| format!("binding relay control listener on {listen}"))?;
        let bound = listener.local_addr()?;
        let acceptor = TlsAcceptor::from(Arc::new(tls));
        let preauth_sem = Arc::new(tokio::sync::Semaphore::new(MAX_PREAUTH_CONNECTIONS));
        let watch_sem = Arc::new(tokio::sync::Semaphore::new(MAX_ACTIVE_WATCHES));
        let join_submit_sem = Arc::new(tokio::sync::Semaphore::new(MAX_ACTIVE_JOIN_SUBMITS));
        let join_wait_sem = Arc::new(tokio::sync::Semaphore::new(max_join_waits));
        let offer_wait_sem = Arc::new(tokio::sync::Semaphore::new(MAX_ACTIVE_OFFERS));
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
                let join_submit_sem = join_submit_sem.clone();
                let join_wait_sem = join_wait_sem.clone();
                let offer_wait_sem = offer_wait_sem.clone();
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
                        res = handle_connection(
                            tls_stream,
                            store,
                            permit,
                            watch_sem,
                            join_submit_sem,
                            join_wait_sem,
                            offer_wait_sem,
                        ) => {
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

    async fn write_json_response_with_connection<W: AsyncWrite + Unpin>(
        writer: &mut W,
        status: u16,
        reason: &str,
        body: &[u8],
        keep_alive: bool,
    ) -> Result<()> {
        let conn = if keep_alive { "keep-alive" } else { "close" };
        let head = format!(
            "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: {conn}\r\n\r\n",
            body.len()
        );
        writer.write_all(head.as_bytes()).await?;
        writer.write_all(body).await?;
        writer.flush().await?;
        Ok(())
    }

    async fn write_json_response<W: AsyncWrite + Unpin>(
        writer: &mut W,
        status: u16,
        reason: &str,
        body: &[u8],
    ) -> Result<()> {
        write_json_response_with_connection(writer, status, reason, body, false).await
    }

    fn parse_hash_hex(hex_str: &str) -> Option<blake3::Hash> {
        let bytes = HEXLOWER.decode(hex_str.as_bytes()).ok()?;
        let arr: [u8; 32] = bytes.as_slice().try_into().ok()?;
        Some(blake3::Hash::from_bytes(arr))
    }

    fn http_reason(code: u16) -> &'static str {
        match code {
            200 => "OK",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            409 => "Conflict",
            410 => "Gone",
            429 => "Too Many Requests",
            503 => "Service Unavailable",
            _ => "Error",
        }
    }

    async fn handle_connection(
        mut tls: tokio_rustls::server::TlsStream<TcpStream>,
        store: Arc<RelaySwarmStore>,
        preauth_permit: tokio::sync::OwnedSemaphorePermit,
        watch_sem: Arc<tokio::sync::Semaphore>,
        join_submit_sem: Arc<tokio::sync::Semaphore>,
        join_wait_sem: Arc<tokio::sync::Semaphore>,
        offer_wait_sem: Arc<tokio::sync::Semaphore>,
    ) -> Result<()> {
        // Allow at most one follow-up request on the same TLS stream after a successful
        // challenge response (`Connection: keep-alive`), avoiding a second TCP+TLS handshake
        // per authenticated control request.
        let mut preauth_permit = Some(preauth_permit);
        for allow_followup in [true, false] {
            let intake_deadline = Instant::now() + PREAUTH_IO_TIMEOUT;
            let head_rem = intake_deadline.saturating_duration_since(Instant::now());
            let Some((head, leftover)) =
                tokio::time::timeout(head_rem, read_head_bytes_allow_eof(&mut tls))
                    .await
                    .map_err(|_| anyhow!("HTTP header read timed out"))??
            else {
                return Ok(());
            };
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
            let wants_keep_alive = allow_followup
                && leftover.len() <= content_length
                && headers
                    .get("connection")
                    .is_some_and(|v| v.eq_ignore_ascii_case("keep-alive"));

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
                write_json_response_with_connection(&mut tls, 200, "OK", &resp, wants_keep_alive).await?;
                if wants_keep_alive {
                    continue;
                }
                return Ok(());
            }

            // Unauthenticated join challenge issuance (gated on an active offer for `inviter`).
            if method == "POST" && path == "/v1/join/challenge" {
                let body_rem = intake_deadline.saturating_duration_since(Instant::now());
                let body = tokio::time::timeout(body_rem, read_exact_body(&mut tls, leftover, content_length))
                    .await
                    .map_err(|_| anyhow!("HTTP body read timed out"))??;
                let req_obj: JoinChallengeReq = match serde_json::from_slice(&body) {
                    Ok(r) => r,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad json\"}").await;
                    }
                };
                let Ok(id) = req_obj.id.parse::<EndpointId>() else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad id\"}").await;
                };
                let Ok(inviter) = req_obj.inviter.parse::<EndpointId>() else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad inviter\"}").await;
                };
                let Some(proof) = parse_hash_hex(&req_obj.proof) else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad proof\"}").await;
                };
                if !store.is_initialized().await.unwrap_or(false) {
                    return write_json_response(
                        &mut tls,
                        503,
                        "Service Unavailable",
                        b"{\"error\":\"swarm not yet initialized on relay\"}",
                    )
                    .await;
                }
                let Some(offer_seq) = store.has_active_offer_matching(&inviter, &id, &proof) else {
                    return write_json_response(&mut tls, 404, "Not Found", b"{\"error\":\"no active join offer\"}").await;
                };
                let challenge = match store.issue_join_challenge(id, inviter, offer_seq) {
                    Ok(c) => c,
                    Err(_) => {
                        return write_json_response(
                            &mut tls,
                            429,
                            "Too Many Requests",
                            b"{\"error\":\"too many pending join challenges\"}",
                        )
                        .await;
                    }
                };
                let resp = serde_json::to_vec(&ChallengeResp { challenge })?;
                write_json_response_with_connection(&mut tls, 200, "OK", &resp, wants_keep_alive).await?;
                if wants_keep_alive {
                    continue;
                }
                return Ok(());
            }

        // Pre-membership join endpoints (signed with single-use join challenge).
        if method == "POST" && (path == "/v1/join/request" || path == "/v1/join/wait") {
            let body_rem = intake_deadline.saturating_duration_since(Instant::now());
            let body = tokio::time::timeout(body_rem, read_exact_body(&mut tls, leftover, content_length))
                .await
                .map_err(|_| anyhow!("HTTP body read timed out"))??;
            let (joiner, bound_inviter, bound_seq) = match store
                .verify_join_auth(&headers, &method, &path_and_query, &body)
                .await
            {
                Ok(triple) => triple,
                Err(AuthError::NotMember(msg)) => {
                    let err_body = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                    return write_json_response(&mut tls, 403, "Forbidden", &err_body).await;
                }
                Err(AuthError::Retryable(code, msg)) => {
                    let err_body = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                    return write_json_response(&mut tls, code, http_reason(code), &err_body).await;
                }
            };
            // Acquire separate post-auth semaphores for short submits vs long-polling waits
            // BEFORE releasing preauth_permit so active waits can never starve new submits.
            let target_sem = if path == "/v1/join/request" {
                &join_submit_sem
            } else {
                &join_wait_sem
            };
            let Ok(_join_permit) = target_sem.clone().try_acquire_owned() else {
                return write_json_response(
                    &mut tls,
                    503,
                    "Service Unavailable",
                    b"{\"error\":\"too many active join requests\"}",
                )
                .await;
            };
            drop(preauth_permit.take());

            return if path == "/v1/join/request" {
                let req_obj: JoinSubmitReq = match serde_json::from_slice(&body) {
                    Ok(r) => r,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad join request\"}").await;
                    }
                };
                let Ok(inviter) = req_obj.inviter.parse::<EndpointId>() else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad inviter\"}").await;
                };
                if inviter != bound_inviter {
                    return write_json_response(&mut tls, 401, "Unauthorized", b"{\"error\":\"challenge inviter mismatch\"}").await;
                }
                match store
                    .submit_join_with_seq(
                        joiner,
                        inviter,
                        Some(bound_seq),
                        &req_obj.secret,
                        &req_obj.label,
                        req_obj.serves,
                    )
                    .await
                {
                    Ok(resp) => {
                        let resp_bytes = serde_json::to_vec(&resp)?;
                        write_json_response(&mut tls, 200, "OK", &resp_bytes).await
                    }
                    Err((code, msg)) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                        write_json_response(&mut tls, code, http_reason(code), &resp).await
                    }
                }
            } else {
                let req_obj: JoinWaitReq = match serde_json::from_slice(&body) {
                    Ok(r) => r,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad join wait\"}").await;
                    }
                };
                let Ok(inviter) = req_obj.inviter.parse::<EndpointId>() else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad inviter\"}").await;
                };
                if inviter != bound_inviter {
                    return write_json_response(&mut tls, 401, "Unauthorized", b"{\"error\":\"challenge inviter mismatch\"}").await;
                }
                match store
                    .wait_join_with_seq(joiner, inviter, Some(bound_seq), &req_obj.secret)
                    .await
                {
                    Ok(resp) => {
                        let resp_bytes = serde_json::to_vec(&resp)?;
                        write_json_response(&mut tls, 200, "OK", &resp_bytes).await
                    }
                    Err((code, msg)) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                        write_json_response(&mut tls, code, http_reason(code), &resp).await
                    }
                }
            };
        }

        // All other endpoints require member challenge-response auth.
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
        drop(preauth_permit.take());
        return match (method.as_str(), path) {
            ("POST", "/v1/swarm/commit") => {
                let entry: SignedEntry = match serde_json::from_slice(&body) {
                    Ok(e) => e,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad entry\"}").await;
                    }
                };
                let offer_fence = match (
                    parse_query_param(query, "offer_hash"),
                    parse_query_param(query, "offer_joiner"),
                ) {
                    (None, None) => None,
                    (Some(hash_str), Some(joiner_str)) => {
                        let Some(hash) = parse_hash_hex(&hash_str) else {
                            return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad offer_hash\"}").await;
                        };
                        let Ok(joiner) = joiner_str.parse::<EndpointId>() else {
                            return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad offer_joiner\"}").await;
                        };
                        Some((hash, joiner))
                    }
                    _ => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"offer_hash and offer_joiner must both be provided\"}").await;
                    }
                };
                match store.commit_entry(caller, entry, offer_fence).await {
                    Ok(CommitOutcome::Committed { epoch, tip_hash }) => {
                        let resp = serde_json::to_vec(&CommitResp { epoch, tip_hash })?;
                        write_json_response(&mut tls, 200, "OK", &resp).await
                    }
                    Ok(CommitOutcome::Conflict { epoch, tip_hash }) => {
                        let resp = serde_json::to_vec(&CommitResp { epoch, tip_hash })?;
                        write_json_response(&mut tls, 409, "Conflict", &resp).await
                    }
                    Ok(CommitOutcome::OfferGone) => {
                        write_json_response(&mut tls, 410, "Gone", b"{\"error\":\"join offer is no longer active\"}").await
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
            ("POST", "/v1/join/offer") => {
                let req_obj: RegisterOfferReq = match serde_json::from_slice(&body) {
                    Ok(r) => r,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad register offer\"}").await;
                    }
                };
                let Some(secret_hash) = parse_hash_hex(&req_obj.secret_hash) else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad secret_hash\"}").await;
                };
                match store
                    .register_offer(caller, secret_hash, Duration::from_secs(req_obj.ttl_secs), req_obj.seq)
                    .await
                {
                    Ok(()) => write_json_response(&mut tls, 200, "OK", b"{}").await,
                    Err((code, msg)) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                        write_json_response(&mut tls, code, http_reason(code), &resp).await
                    }
                }
            }
            ("DELETE", "/v1/join/offer") => {
                let req_obj: CancelOfferReq = match serde_json::from_slice(&body) {
                    Ok(r) => r,
                    Err(_) => {
                        return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad cancel offer\"}").await;
                    }
                };
                let Some(secret_hash) = parse_hash_hex(&req_obj.secret_hash) else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad secret_hash\"}").await;
                };
                match store.cancel_offer(caller, secret_hash, req_obj.seq).await {
                    Ok(()) => write_json_response(&mut tls, 200, "OK", b"{}").await,
                    Err((code, msg)) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                        write_json_response(&mut tls, code, http_reason(code), &resp).await
                    }
                }
            }
            ("GET", "/v1/join/offer/wait") => {
                let Ok(_offer_wait_permit) = offer_wait_sem.try_acquire_owned() else {
                    return write_json_response(
                        &mut tls,
                        503,
                        "Service Unavailable",
                        b"{\"error\":\"too many active offer waits\"}",
                    )
                    .await;
                };
                let Some(secret_hash) = parse_query_param(query, "secret_hash")
                    .as_deref()
                    .and_then(parse_hash_hex)
                else {
                    return write_json_response(&mut tls, 400, "Bad Request", b"{\"error\":\"bad secret_hash\"}").await;
                };
                match store.wait_offer(caller, secret_hash).await {
                    Ok(resp) => {
                        let resp_bytes = serde_json::to_vec(&resp)?;
                        write_json_response(&mut tls, 200, "OK", &resp_bytes).await
                    }
                    Err((code, msg)) => {
                        let resp = serde_json::to_vec(&serde_json::json!({"error": msg}))?;
                        write_json_response(&mut tls, code, http_reason(code), &resp).await
                    }
                }
            }
            ("GET", "/v1/swarm/log") => {
                let since = parse_since(query);
                let Some((epoch, tip_hash, entries, has_more)) = store.entries_since(caller, since).await? else {
                    return write_json_response(&mut tls, 403, "Forbidden", b"{\"error\":\"not an active member\"}").await;
                };
                let resp = serde_json::to_vec(&LogResp {
                    epoch,
                    tip_hash,
                    entries,
                    has_more,
                    relay_version: Some(crate::build_version()),
                })?;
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
        };
        }
        Ok(())
    }

    fn parse_query_param(query: &str, key: &str) -> Option<String> {
        for (k, v) in url::form_urlencoded::parse(query.as_bytes()) {
            if k == key {
                return Some(v.into_owned());
            }
        }
        None
    }

    fn parse_since(query: &str) -> u64 {
        parse_query_param(query, "since")
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0)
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
                    color: None,
                },
            )
            .unwrap()
            .unwrap();
            tip = verify_next_entry(&tip, &entry).unwrap();
            assert!(matches!(
                store.commit_entry(founder_key.public(), entry, None).await.unwrap(),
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
                    color: None,
                },
            )
            .unwrap()
            .unwrap();
            tip2 = verify_next_entry(&tip2, &entry).unwrap();
            assert!(matches!(
                store.commit_entry(founder_key.public(), entry, None).await.unwrap(),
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
                color: None,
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
            color: None,
        }).unwrap().unwrap();
        for entry in [kick, later] {
            assert!(matches!(
                store.commit_entry(founder.public(), entry, None).await.unwrap(),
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
                color: None,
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

    #[tokio::test(flavor = "multi_thread")]
    async fn join_offer_admin_gate_burn_isolation_and_revocation() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let admin1 = SecretKey::generate();
        let admin2 = SecretKey::generate();
        let member = SecretKey::generate();
        let joiner = SecretKey::generate();
        let relay_url: RelayUrl = "https://127.0.0.1:40000".parse().unwrap();
        let genesis = swarm::create_genesis(
            &admin1,
            "admin1",
            true,
            swarm::RelayInfo::from_der(relay_url, &ca),
            vec![
                swarm::MemberRecord {
                    id: admin2.public(),
                    label: "admin2".into(),
                    role: swarm::Role::Admin,
                    serves: false,
                    color: None,
                },
                swarm::MemberRecord {
                    id: member.public(),
                    label: "member".into(),
                    role: swarm::Role::Member,
                    serves: false,
                    color: None,
                },
            ],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();
        let store = server::RelaySwarmStore::open(&relay_dir).unwrap();

        let secret = "deadbeef";
        let secret_hash = blake3::hash(secret.as_bytes());

        // Non-admin member cannot register or wait on an offer (403).
        assert_eq!(
            store.register_offer(member.public(), secret_hash, Duration::from_secs(60), 1).await.unwrap_err().0,
            403
        );
        assert_eq!(
            store.wait_offer(member.public(), secret_hash).await.unwrap_err().0,
            403
        );

        // Register offer for admin1; 5 wrong secrets burn the Open offer.
        store.register_offer(admin1.public(), secret_hash, Duration::from_secs(60), 1).await.unwrap();
        assert!(store.has_active_offer_for(&admin1.public()));
        for i in 0..5 {
            let resp = store
                .submit_join(joiner.public(), admin1.public(), &format!("wrong-{i}"), "j", false)
                .await;
            assert_eq!(resp.status, "denied");
        }
        assert!(!store.has_active_offer_for(&admin1.public()), "5 wrong secrets must burn Open offer");

        // Join challenge cap does not evict member challenges.
        let member_ch = store.issue_challenge(admin1.public()).unwrap();
        for _ in 0..server::MAX_PENDING_JOIN_CHALLENGES {
            let _ = store.issue_join_challenge(SecretKey::generate().public(), admin1.public(), 1);
        }
        assert!(
            store.issue_join_challenge(SecretKey::generate().public(), admin1.public(), 1).is_err(),
            "join challenge table should be full"
        );
        let member_sig = admin1.sign(&auth_sign_message(
            &HEXLOWER.decode(member_ch.as_bytes()).unwrap(),
            "GET",
            "/v1/swarm/log?since=0",
            b"",
        ));
        let mut headers = HashMap::new();
        headers.insert("x-cterm-id".into(), admin1.public().to_string());
        headers.insert("x-cterm-challenge".into(), member_ch);
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&member_sig.to_bytes()));
        assert!(store.verify_auth(&headers, "GET", "/v1/swarm/log?since=0", b"").await.is_ok());

        // Revoked admin's offer and seq state are removed immediately on kick commit.
        store.register_offer(admin2.public(), secret_hash, Duration::from_secs(60), 7).await.unwrap();
        assert!(store.has_active_offer_for(&admin2.public()));
        let kick = swarm::propose_kick(&genesis, &admin1, admin2.public()).unwrap().unwrap();
        assert!(matches!(
            store.commit_entry(admin1.public(), kick, None).await.unwrap(),
            server::CommitOutcome::Committed { .. }
        ));
        assert!(!store.has_active_offer_for(&admin2.public()));
        assert_eq!(
            store.wait_offer(admin2.public(), secret_hash).await.unwrap_err().0,
            403
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn join_offer_seq_ordering_and_replacement_at_capacity() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let founder = SecretKey::generate();
        let extra_admins: Vec<SecretKey> =
            (0..server::MAX_ACTIVE_OFFERS).map(|_| SecretKey::generate()).collect();
        let relay_url: RelayUrl = "https://127.0.0.1:40000".parse().unwrap();
        let genesis = swarm::create_genesis(
            &founder,
            "founder",
            true,
            swarm::RelayInfo::from_der(relay_url, &ca),
            extra_admins
                .iter()
                .enumerate()
                .map(|(i, k)| swarm::MemberRecord {
                    id: k.public(),
                    label: format!("admin-{i}"),
                    role: swarm::Role::Admin,
                    serves: false,
                    color: None,
                })
                .collect(),
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();
        let store = server::RelaySwarmStore::open(&relay_dir).unwrap();

        let h1 = blake3::hash(b"secret-1");
        let h2 = blake3::hash(b"secret-2");
        let h3 = blake3::hash(b"secret-3");

        store.register_offer(founder.public(), h1, Duration::from_secs(60), 1).await.unwrap();
        store.register_offer(founder.public(), h2, Duration::from_secs(60), 2).await.unwrap();

        // Late registration with lower/equal seq rejected with 409.
        assert_eq!(
            store.register_offer(founder.public(), h1, Duration::from_secs(60), 1).await.unwrap_err().0,
            409
        );
        assert_eq!(
            store.register_offer(founder.public(), h1, Duration::from_secs(60), 2).await.unwrap_err().0,
            409
        );

        // Stale cancel with old secret_hash and lower seq cannot delete offer 2.
        store.cancel_offer(founder.public(), h1, 1).await.unwrap();
        assert!(store.has_active_offer_for(&founder.public()));

        // Fill table to MAX_ACTIVE_OFFERS (founder + 63 others = 64).
        for k in &extra_admins[..server::MAX_ACTIVE_OFFERS - 1] {
            store.register_offer(k.public(), h1, Duration::from_secs(60), 1).await.unwrap();
        }
        // A 65th distinct admin is rejected with 429.
        let overflow_admin = &extra_admins[server::MAX_ACTIVE_OFFERS - 1];
        assert_eq!(
            store.register_offer(overflow_admin.public(), h1, Duration::from_secs(60), 1).await.unwrap_err().0,
            429
        );
        // Replacing an existing admin's offer at capacity succeeds.
        store.register_offer(founder.public(), h3, Duration::from_secs(60), 3).await.unwrap();
        assert!(store.has_active_offer_for(&founder.public()));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn join_auth_rejects_tampering_replay_and_wait_join_rejects_open_offer() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let founder = SecretKey::generate();
        let joiner = SecretKey::generate();
        let relay_url: RelayUrl = "https://127.0.0.1:40000".parse().unwrap();
        let genesis = swarm::create_genesis(
            &founder,
            "founder",
            true,
            swarm::RelayInfo::from_der(relay_url, &ca),
            vec![],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();
        let store = server::RelaySwarmStore::open(&relay_dir).unwrap();

        let ch = store.issue_join_challenge(joiner.public(), founder.public(), 1).unwrap();
        let ch_bytes = HEXLOWER.decode(ch.as_bytes()).unwrap();
        let sig = joiner.sign(&auth_sign_message(&ch_bytes, "POST", "/v1/join/request", b"orig"));
        let mut headers = HashMap::new();
        headers.insert("x-cterm-id".into(), joiner.public().to_string());
        headers.insert("x-cterm-challenge".into(), ch);
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&sig.to_bytes()));

        // Tampered body rejected with 401 and consumes challenge.
        let err = store
            .verify_join_auth(&headers, "POST", "/v1/join/request", b"tampered")
            .await
            .unwrap_err();
        assert!(matches!(err, server::AuthError::Retryable(401, _)));

        // Replayed challenge rejected with 401 even with original body.
        let err = store
            .verify_join_auth(&headers, "POST", "/v1/join/request", b"orig")
            .await
            .unwrap_err();
        assert!(matches!(err, server::AuthError::Retryable(401, _)));

        // Fresh challenge succeeds once, then replay fails.
        let ch2 = store.issue_join_challenge(joiner.public(), founder.public(), 1).unwrap();
        let ch2_bytes = HEXLOWER.decode(ch2.as_bytes()).unwrap();
        let sig2 = joiner.sign(&auth_sign_message(&ch2_bytes, "POST", "/v1/join/request", b"orig"));
        headers.insert("x-cterm-challenge".into(), ch2);
        headers.insert("x-cterm-sig".into(), BASE64URL_NOPAD.encode(&sig2.to_bytes()));
        assert_eq!(
            store.verify_join_auth(&headers, "POST", "/v1/join/request", b"orig").await.unwrap(),
            (joiner.public(), founder.public(), 1)
        );
        assert!(matches!(
            store.verify_join_auth(&headers, "POST", "/v1/join/request", b"orig").await.unwrap_err(),
            server::AuthError::Retryable(401, _)
        ));

        // wait_join rejects Open offer immediately (even with the right secret) without acting as an oracle.
        let secret = "correct-secret";
        store
            .register_offer(founder.public(), blake3::hash(secret.as_bytes()), Duration::from_secs(60), 1)
            .await
            .unwrap();
        assert_eq!(
            store.wait_join(joiner.public(), founder.public(), secret).await.status,
            "denied"
        );
        assert_eq!(
            store.wait_join(joiner.public(), founder.public(), "wrong").await.status,
            "denied"
        );
        assert!(store.has_active_offer_for(&founder.public()));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn fetch_full_log_paginates_across_multiple_batches_without_installing() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let founder_key = SecretKey::generate();
        let joiner_key = SecretKey::generate();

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
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&s1.entries).unwrap()).unwrap();

        let store = Arc::new(server::RelaySwarmStore::open_with_budget(&relay_dir, 1).unwrap());
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let (_addr, _shutdown, _task) = server::spawn_control_server(
            std::net::SocketAddr::from(([127, 0, 0, 1], control_port)),
            tls,
            store.clone(),
        )
        .await
        .unwrap();

        let mut tip = s1;
        for id in [SecretKey::generate().public(), SecretKey::generate().public(), joiner_key.public()] {
            let entry = swarm::propose_add_member(
                &tip,
                &founder_key,
                swarm::MemberRecord {
                    id,
                    label: "node".into(),
                    role: swarm::Role::Admin,
                    serves: true,
                    color: None,
                },
            )
            .unwrap()
            .unwrap();
            tip = verify_next_entry(&tip, &entry).unwrap();
            assert!(matches!(
                store.commit_entry(founder_key.public(), entry, None).await.unwrap(),
                server::CommitOutcome::Committed { .. }
            ));
        }

        let joiner_client = ControlClient::new(&relay_url, &ca, joiner_key.clone()).unwrap();
        let fetched = joiner_client.fetch_full_log(Duration::from_secs(5)).await.unwrap();
        assert_eq!(fetched.epoch, 4);
        assert_eq!(fetched.tip_hash, tip.tip_hash);
        assert!(fetched.is_member(&joiner_key.public()));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn pending_approval_cutoff_fences_late_commit_and_requires_challenge_proof() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let founder = SecretKey::generate();
        let joiner_before = SecretKey::generate();
        let joiner_after = SecretKey::generate();
        let outsider = SecretKey::generate();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let control_port = listener.local_addr().unwrap().port();
        drop(listener);
        let relay_url: RelayUrl = format!("https://127.0.0.1:{}", control_port - 1).parse().unwrap();

        let genesis = swarm::create_genesis(
            &founder,
            "founder",
            true,
            swarm::RelayInfo::from_der(relay_url.clone(), &ca),
            vec![],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();

        // Short pending approval cutoff (250ms) so we can test both before and after deterministically.
        let store = Arc::new(
            server::RelaySwarmStore::open(&relay_dir)
                .unwrap()
                .with_pending_approval_ttl(Duration::from_millis(250)),
        );
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let (_addr, _shutdown, _task) = server::spawn_control_server(
            std::net::SocketAddr::from(([127, 0, 0, 1], control_port)),
            tls,
            store.clone(),
        )
        .await
        .unwrap();

        // 1. Outsider who only knows founder's public ID cannot obtain a join challenge or burn the offer.
        let secret1 = "secret-before-cutoff";
        let hash1 = blake3::hash(secret1.as_bytes());
        store
            .register_offer(founder.public(), hash1, Duration::from_secs(60), 1)
            .await
            .unwrap();
        let outsider_client = ControlClient::new(&relay_url, &ca, outsider.clone()).unwrap();
        for i in 0..6 {
            assert_eq!(
                outsider_client
                    .submit_join_request(
                        founder.public(),
                        &format!("guess-{i}"),
                        "outsider",
                        false,
                        Duration::from_secs(5),
                    )
                    .await
                    .unwrap(),
                JoinSubmitStatus::Denied
            );
        }
        assert!(
            store.has_active_offer_for(&founder.public()),
            "wrong-proof outsider attempts must not burn the open offer"
        );

        // 2. Approval immediately BEFORE the pending cutoff succeeds.
        let client_before = ControlClient::new(&relay_url, &ca, joiner_before.clone()).unwrap();
        assert_eq!(
            client_before
                .submit_join_request(founder.public(), secret1, "before", false, Duration::from_secs(5))
                .await
                .unwrap(),
            JoinSubmitStatus::Pending
        );
        let entry_before = swarm::propose_add_member(
            &genesis,
            &founder,
            swarm::MemberRecord {
                id: joiner_before.public(),
                label: "before".into(),
                role: swarm::Role::Admin,
                serves: false,
                color: None,
            },
        )
        .unwrap()
        .unwrap();
        // Mismatched offer_hash or offer_joiner against an active Pending offer returns OfferGone.
        assert!(matches!(
            store
                .commit_entry(
                    founder.public(),
                    entry_before.clone(),
                    Some((blake3::hash(b"wrong-secret"), joiner_before.public())),
                )
                .await
                .unwrap(),
            server::CommitOutcome::OfferGone
        ));
        assert!(matches!(
            store
                .commit_entry(
                    founder.public(),
                    entry_before.clone(),
                    Some((hash1, outsider.public())),
                )
                .await
                .unwrap(),
            server::CommitOutcome::OfferGone
        ));
        assert!(matches!(
            store
                .commit_entry(founder.public(), entry_before.clone(), Some((hash1, joiner_before.public())))
                .await
                .unwrap(),
            server::CommitOutcome::Committed { epoch: 2, .. }
        ));
        let tip2 = verify_next_entry(&genesis, &entry_before).unwrap();

        // 3. Approval immediately AFTER the pending cutoff is rejected with OfferGone (410).
        let secret2 = "secret-after-cutoff";
        let hash2 = blake3::hash(secret2.as_bytes());
        store
            .register_offer(founder.public(), hash2, Duration::from_secs(60), 2)
            .await
            .unwrap();
        let client_after = ControlClient::new(&relay_url, &ca, joiner_after.clone()).unwrap();
        assert_eq!(
            client_after
                .submit_join_request(founder.public(), secret2, "after", false, Duration::from_secs(5))
                .await
                .unwrap(),
            JoinSubmitStatus::Pending
        );
        // Wait past the 250ms pending approval cutoff while offer.expires (60s) is still far away.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let entry_after = swarm::propose_add_member(
            &tip2,
            &founder,
            swarm::MemberRecord {
                id: joiner_after.public(),
                label: "after".into(),
                role: swarm::Role::Admin,
                serves: false,
                color: None,
            },
        )
        .unwrap()
        .unwrap();
        assert!(matches!(
            store
                .commit_entry(founder.public(), entry_after, Some((hash2, joiner_after.public())))
                .await
                .unwrap(),
            server::CommitOutcome::OfferGone
        ));
        assert!(!store.is_active_member(&joiner_after.public()).await.unwrap());
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn full_join_wait_pool_does_not_starve_new_submit() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let admin1 = SecretKey::generate();
        let admin2 = SecretKey::generate();
        let joiner1 = SecretKey::generate();
        let joiner2 = SecretKey::generate();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let control_port = listener.local_addr().unwrap().port();
        drop(listener);
        let relay_url: RelayUrl = format!("https://127.0.0.1:{}", control_port - 1).parse().unwrap();

        let genesis = swarm::create_genesis(
            &admin1,
            "admin1",
            true,
            swarm::RelayInfo::from_der(relay_url.clone(), &ca),
            vec![swarm::MemberRecord {
                id: admin2.public(),
                label: "admin2".into(),
                role: swarm::Role::Admin,
                serves: false,
                color: None,
            }],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();

        // Cap the join-wait pool at 1 permit so one long-polling waiter fills it completely.
        let store = Arc::new(server::RelaySwarmStore::open(&relay_dir).unwrap());
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let (_addr, _shutdown, _task) = server::spawn_control_server_with_join_wait_cap(
            std::net::SocketAddr::from(([127, 0, 0, 1], control_port)),
            tls,
            store.clone(),
            1,
        )
        .await
        .unwrap();

        let secret1 = "secret-wait-1";
        let secret2 = "secret-submit-2";
        store
            .register_offer(admin1.public(), blake3::hash(secret1.as_bytes()), Duration::from_secs(60), 1)
            .await
            .unwrap();
        store
            .register_offer(admin2.public(), blake3::hash(secret2.as_bytes()), Duration::from_secs(60), 1)
            .await
            .unwrap();

        // joiner1 submits and holds the single join-wait permit in a long-poll.
        let c1 = ControlClient::new(&relay_url, &ca, joiner1.clone()).unwrap();
        assert_eq!(
            c1.submit_join_request(admin1.public(), secret1, "j1", false, Duration::from_secs(5))
                .await
                .unwrap(),
            JoinSubmitStatus::Pending
        );
        let c1_wait = c1.clone();
        let admin1_id = admin1.public();
        let wait_task = tokio::spawn(async move {
            c1_wait
                .wait_join_request(admin1_id, secret1, Duration::from_secs(5))
                .await
        });

        // Wait until joiner1's /v1/join/wait holds the sole wait permit (verified by a second wait returning HTTP 503).
        let c2 = ControlClient::new(&relay_url, &ca, joiner2.clone()).unwrap();
        let mut wait_pool_full = false;
        for _ in 0..40 {
            if let Err(ControlError::Transport(err)) =
                c1.wait_join_request(admin1.public(), secret1, Duration::from_secs(2)).await
                && err.to_string().contains("503")
            {
                wait_pool_full = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        assert!(wait_pool_full, "join wait pool should be saturated by joiner1 (HTTP 503)");

        // While the wait pool is 100% full, joiner2's fresh submit MUST succeed with Pending.
        assert_eq!(
            c2.submit_join_request(admin2.public(), secret2, "j2", false, Duration::from_secs(5))
                .await
                .unwrap(),
            JoinSubmitStatus::Pending
        );
        assert!(!wait_task.is_finished(), "joiner1 long-poll must still hold the wait permit");

        wait_task.abort();
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn join_challenge_is_scoped_to_inviter_and_offer_seq() {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();

        let admin_a = SecretKey::generate();
        let admin_b = SecretKey::generate();
        let attacker = SecretKey::generate();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let control_port = listener.local_addr().unwrap().port();
        drop(listener);
        let relay_url: RelayUrl = format!("https://127.0.0.1:{}", control_port - 1).parse().unwrap();

        let genesis = swarm::create_genesis(
            &admin_a,
            "admin-a",
            true,
            swarm::RelayInfo::from_der(relay_url.clone(), &ca),
            vec![swarm::MemberRecord {
                id: admin_b.public(),
                label: "admin-b".into(),
                role: swarm::Role::Admin,
                serves: false,
                color: None,
            }],
        )
        .unwrap();
        relay::init_swarm(&relay_dir, &swarm::serialize_log(&genesis.entries).unwrap()).unwrap();

        let store = Arc::new(server::RelaySwarmStore::open(&relay_dir).unwrap());
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let (_addr, _shutdown, _task) = server::spawn_control_server(
            std::net::SocketAddr::from(([127, 0, 0, 1], control_port)),
            tls,
            store.clone(),
        )
        .await
        .unwrap();

        let secret_a = "secret-offer-a";
        let secret_b = "secret-offer-b";
        store
            .register_offer(admin_a.public(), blake3::hash(secret_a.as_bytes()), Duration::from_secs(60), 1)
            .await
            .unwrap();
        store
            .register_offer(admin_b.public(), blake3::hash(secret_b.as_bytes()), Duration::from_secs(60), 1)
            .await
            .unwrap();

        let attacker_client = ControlClient::new(&relay_url, &ca, attacker.clone()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);

        // Obtain 6 challenges legitimately for Offer A, and try to spend them against Offer B
        // with wrong secrets. Each must be rejected with 401 and must NEVER burn Offer B.
        for i in 0..6 {
            let (ch, reused_tls) = attacker_client
                .fetch_join_challenge_by(admin_a.public(), secret_a, deadline)
                .await
                .unwrap()
                .expect("challenge for Offer A should succeed");
            assert!(reused_tls.is_some(), "relay should keep TLS alive after challenge");
            let body = serde_json::to_vec(&JoinSubmitReq {
                inviter: admin_b.public().to_string(),
                secret: format!("wrong-{i}"),
                label: "attacker".into(),
                serves: false,
            })
            .unwrap();
            let (status, _) = attacker_client
                .signed_request_by(reused_tls, &ch, "POST", "/v1/join/request", &body, deadline, || Ok(()))
                .await
                .unwrap();
            assert_eq!(status, 401, "challenge for Offer A must not apply to Offer B");
        }
        assert!(
            store.has_active_offer_for(&admin_b.public()),
            "Offer B must not be burned by challenges issued for Offer A"
        );

        // Challenge issued for Offer A seq=1 must also be rejected (401) once Offer A is replaced by seq=2.
        let (ch_seq1, reused_tls_seq1) = attacker_client
            .fetch_join_challenge_by(admin_a.public(), secret_a, deadline)
            .await
            .unwrap()
            .unwrap();
        assert!(reused_tls_seq1.is_some(), "relay should keep TLS alive after challenge");
        store
            .register_offer(admin_a.public(), blake3::hash(b"secret-offer-a-v2"), Duration::from_secs(60), 2)
            .await
            .unwrap();
        let body_a = serde_json::to_vec(&JoinSubmitReq {
            inviter: admin_a.public().to_string(),
            secret: secret_a.into(),
            label: "attacker".into(),
            serves: false,
        })
        .unwrap();
        let (status, _) = attacker_client
            .signed_request_by(reused_tls_seq1, &ch_seq1, "POST", "/v1/join/request", &body_a, deadline, || Ok(()))
            .await
            .unwrap();
        assert_eq!(status, 401, "challenge for seq=1 must not apply to replacement seq=2");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn lease_watcher_reconnects_after_half_open_blackhole() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let founder = SecretKey::generate();
        let member = Arc::new(StateDir::open(dir.path().join("member")).unwrap());
        let member_id = member.node_key().unwrap().public();
        let store = Arc::new(server::RelaySwarmStore::open(&relay_dir).unwrap());
        let (real_addr, _shutdown, _server_task) = server::spawn_control_server(
            (ip, 0).into(),
            tls,
            store.clone(),
        )
        .await
        .unwrap();

        // TCP proxy in front of the real control server that can silently blackhole the first
        // connection (keeping both TCP halves open without sending FIN/RST, simulating sleep/DHCP
        // IP change) while allowing subsequent connections to pass through normally.
        let proxy_listener = tokio::net::TcpListener::bind((ip, 0)).await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap();
        let blackhole_first = Arc::new(AtomicBool::new(false));
        let blackhole_notify = Arc::new(tokio::sync::Notify::new());
        let conn_count = Arc::new(AtomicUsize::new(0));
        let proxy_blackhole = blackhole_first.clone();
        let proxy_notify = blackhole_notify.clone();
        let proxy_count = conn_count.clone();
        let proxy_task = tokio::spawn(async move {
            // Keep blackholed sockets alive for the duration of the test so the client never sees EOF/RST.
            let mut held_sockets = Vec::new();
            while let Ok((mut client, _)) = proxy_listener.accept().await {
                let idx = proxy_count.fetch_add(1, Ordering::SeqCst);
                let Ok(mut upstream) = TcpStream::connect(real_addr).await else {
                    continue;
                };
                if idx == 0 {
                    let bh = proxy_blackhole.clone();
                    let notify = proxy_notify.clone();
                    let (mut cr, mut cw) = client.into_split();
                    let (mut ur, mut uw) = upstream.into_split();
                    let mut buf_c = [0u8; 4096];
                    let mut buf_u = [0u8; 4096];
                    loop {
                        if bh.load(Ordering::SeqCst) {
                            break;
                        }
                        tokio::select! {
                            _ = notify.notified() => break,
                            n = cr.read(&mut buf_c) => match n {
                                Ok(0) | Err(_) => break,
                                Ok(n) => { let _ = uw.write_all(&buf_c[..n]).await; }
                            },
                            n = ur.read(&mut buf_u) => match n {
                                Ok(0) | Err(_) => break,
                                Ok(n) => { let _ = cw.write_all(&buf_u[..n]).await; }
                            },
                        }
                    }
                    // Hold the sockets open without reading/writing so client sees a half-open zombie.
                    held_sockets.push((cr, cw, ur, uw));
                } else {
                    tokio::spawn(async move {
                        let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                    });
                }
            }
        });

        let url: RelayUrl = format!("https://127.0.0.1:{}", proxy_addr.port() - 1).parse().unwrap();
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
                serves: true,
                color: None,
            }],
        )
        .unwrap();
        let log_bytes = swarm::serialize_log(&genesis.entries).unwrap();
        relay::init_swarm(&relay_dir, &log_bytes).unwrap();
        swarm::install_verified_log(&member, &log_bytes).unwrap();

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<LeaseEvent>();
        let lease = LeaseConfig {
            ttl: Duration::from_millis(300),
            heartbeat: Duration::from_millis(100),
        };
        let _handle = spawn_lease_watcher(member.clone(), lease, None, None, move |ev| {
            let _ = tx.send(ev);
        });

        // Wait for initial LeaseValid on connection #0.
        let got_initial = tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(ev) = rx.recv().await {
                if matches!(ev, LeaseEvent::LeaseValid) {
                    return true;
                }
            }
            false
        })
        .await
        .expect("timed out waiting for initial LeaseValid");
        assert!(got_initial);

        // Silently blackhole connection #0 without closing TCP.
        blackhole_first.store(true, Ordering::SeqCst);
        blackhole_notify.notify_waiters();

        // Watcher must drop the zombie socket via ping_timeout before lease expiry, reconnect
        // through the proxy, and emit Reconnected + LeaseValid without staying wedged.
        let recovered = tokio::time::timeout(Duration::from_secs(3), async {
            let mut saw_reconnected = false;
            while let Some(ev) = rx.recv().await {
                match ev {
                    LeaseEvent::Reconnected => saw_reconnected = true,
                    LeaseEvent::LeaseValid if saw_reconnected => return true,
                    _ => {}
                }
            }
            false
        })
        .await;
        proxy_task.abort();
        assert!(
            matches!(recovered, Ok(true)),
            "lease watcher stayed permanently wedged on half-open TCP socket instead of reconnecting"
        );
        assert!(
            conn_count.load(Ordering::SeqCst) >= 2,
            "lease watcher must open a new TCP connection after blackhole"
        );
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn lease_watcher_notify_wake_breaks_half_open_socket_immediately() {
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip = "127.0.0.1".parse().unwrap();
        let ca = relay::root(&relay_dir, ip).unwrap();
        let tls = relay::server_tls_config(&relay_dir, ip).unwrap();
        let founder = SecretKey::generate();
        let member = Arc::new(StateDir::open(dir.path().join("member")).unwrap());
        let member_id = member.node_key().unwrap().public();
        let store = Arc::new(server::RelaySwarmStore::open(&relay_dir).unwrap());
        let (real_addr, _shutdown, _server_task) = server::spawn_control_server(
            (ip, 0).into(),
            tls,
            store.clone(),
        )
        .await
        .unwrap();

        let proxy_listener = tokio::net::TcpListener::bind((ip, 0)).await.unwrap();
        let proxy_addr = proxy_listener.local_addr().unwrap();
        let blackhole_first = Arc::new(AtomicBool::new(false));
        let blackhole_notify = Arc::new(tokio::sync::Notify::new());
        let conn_count = Arc::new(AtomicUsize::new(0));
        let proxy_blackhole = blackhole_first.clone();
        let proxy_notify = blackhole_notify.clone();
        let proxy_count = conn_count.clone();
        let proxy_task = tokio::spawn(async move {
            let mut held_sockets = Vec::new();
            while let Ok((mut client, _)) = proxy_listener.accept().await {
                let idx = proxy_count.fetch_add(1, Ordering::SeqCst);
                let Ok(mut upstream) = TcpStream::connect(real_addr).await else {
                    continue;
                };
                if idx == 0 {
                    let bh = proxy_blackhole.clone();
                    let notify = proxy_notify.clone();
                    let (mut cr, mut cw) = client.into_split();
                    let (mut ur, mut uw) = upstream.into_split();
                    let mut buf_c = [0u8; 4096];
                    let mut buf_u = [0u8; 4096];
                    loop {
                        if bh.load(Ordering::SeqCst) {
                            break;
                        }
                        tokio::select! {
                            _ = notify.notified() => break,
                            n = cr.read(&mut buf_c) => match n {
                                Ok(0) | Err(_) => break,
                                Ok(n) => { let _ = uw.write_all(&buf_c[..n]).await; }
                            },
                            n = ur.read(&mut buf_u) => match n {
                                Ok(0) | Err(_) => break,
                                Ok(n) => { let _ = cw.write_all(&buf_u[..n]).await; }
                            },
                        }
                    }
                    held_sockets.push((cr, cw, ur, uw));
                } else {
                    tokio::spawn(async move {
                        let _ = tokio::io::copy_bidirectional(&mut client, &mut upstream).await;
                    });
                }
            }
        });

        let url: RelayUrl = format!("https://127.0.0.1:{}", proxy_addr.port() - 1).parse().unwrap();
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
                serves: true,
                color: None,
            }],
        )
        .unwrap();
        let log_bytes = swarm::serialize_log(&genesis.entries).unwrap();
        relay::init_swarm(&relay_dir, &log_bytes).unwrap();
        swarm::install_verified_log(&member, &log_bytes).unwrap();

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<LeaseEvent>();
        // Production-scale 30s TTL / 10s heartbeat: without notify_wake this would wait >=10s.
        let handle = spawn_lease_watcher(member.clone(), LeaseConfig::default(), None, None, move |ev| {
            let _ = tx.send(ev);
        });

        tokio::time::timeout(Duration::from_secs(5), async {
            while let Some(ev) = rx.recv().await {
                if matches!(ev, LeaseEvent::LeaseValid) {
                    return;
                }
            }
            panic!("channel closed");
        })
        .await
        .expect("timed out waiting for initial LeaseValid");

        blackhole_first.store(true, Ordering::SeqCst);
        blackhole_notify.notify_waiters();
        handle.notify_wake();

        let reconnected = tokio::time::timeout(Duration::from_secs(2), async {
            let mut saw_reconnected = false;
            while let Some(ev) = rx.recv().await {
                match ev {
                    LeaseEvent::Reconnected => saw_reconnected = true,
                    LeaseEvent::LeaseValid if saw_reconnected => return true,
                    _ => {}
                }
            }
            false
        })
        .await;
        proxy_task.abort();
        assert!(
            matches!(reconnected, Ok(true)),
            "notify_wake must reconnect immediately without waiting for heartbeat or lease TTL"
        );
        assert!(conn_count.load(Ordering::SeqCst) >= 2);
    }
}
