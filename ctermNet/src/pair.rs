//! Swarm join offers (`v=2`, direct-only `Relay::Off`): single atomic `pairing.json` state
//! machine under `pairing.lock`, explicit confirmation bound to `(secret, EndpointId)`,
//! commit-before-reply, and idempotent lost-reply / crash-mid-commit recovery.

use std::{
    net::SocketAddr,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::HEXLOWER;
use iroh::{EndpointAddr, EndpointId, endpoint::Connection};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};

use crate::{
    control::{ControlClient, ControlError},
    endpoint::{self, PAIR_ALPN},
    state::{StateDir, read_private, sanitize_label, write_private},
    swarm::{
        self, MAX_ENTRY_BYTES, MemberRecord, Role, SignedEntry, VerifiedSwarm,
        install_verified_log_expecting, load_state_swarm, propose_add_member, serialize_log,
    },
};

/// How long an offer stays valid.
pub const OFFER_TTL: Duration = Duration::from_secs(10 * 60);
/// Wrong secrets an offer takes before it is withdrawn.
const MAX_FAILURES: u32 = 5;
const MAX_REQUEST_LINE: usize = 4096;
const MAX_ENTRY_LINE: usize = MAX_ENTRY_BYTES + 4096;
const APPROVAL_WAIT_TIMEOUT: Duration = Duration::from_secs(60);
const IO_TIMEOUT: Duration = Duration::from_secs(10);

const PAIRING_FILE: &str = "pairing.json";
const PAIRING_LOCK: &str = "pairing.lock";
const OUTCOME_FILE: &str = "pairing-outcome.json";

/// Compact `v=2` join code: inviter identity, display name, CSPRNG secret, and direct addresses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingCode {
    pub id: EndpointId,
    pub name: String,
    pub secret: String,
    pub addrs: Vec<SocketAddr>,
    pub relay: Option<String>,
    pub relay_ca: Option<Vec<u8>>,
}

impl PairingCode {
    pub fn encode(&self) -> String {
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        query.append_pair("v", "2");
        query.append_pair("id", &self.id.to_string());
        query.append_pair("name", &self.name);
        query.append_pair("s", &self.secret);
        for addr in &self.addrs {
            query.append_pair("addr", &addr.to_string());
        }
        if let (Some(relay), Some(ca)) = (&self.relay, &self.relay_ca) {
            query.append_pair("r", relay);
            query.append_pair("ca", &data_encoding::BASE64URL_NOPAD.encode(ca));
        }
        format!("cterm://pair?{}", query.finish())
    }

    pub fn decode(code: &str) -> Result<Self> {
        let url = url::Url::parse(code.trim()).context("not a pairing code")?;
        if url.scheme() != "cterm" || url.host_str() != Some("pair") {
            bail!("not a pairing code");
        }
        let (mut id, mut name, mut secret, mut addrs) = (None, None, None, Vec::new());
        let (mut relay, mut relay_ca) = (None, None);
        let mut version = None;
        for (key, value) in url.query_pairs() {
            match key.as_ref() {
                "v" => {
                    if version.is_some() {
                        bail!("duplicate v parameter in pairing code");
                    }
                    version = Some(value.into_owned());
                }
                "id" => {
                    if id.is_some() {
                        bail!("duplicate id parameter in pairing code");
                    }
                    id = Some(value.parse::<EndpointId>().context("bad host id")?);
                }
                "name" => {
                    if name.is_some() {
                        bail!("duplicate name parameter in pairing code");
                    }
                    name = Some(value.into_owned());
                }
                "s" => {
                    if secret.is_some() {
                        bail!("duplicate s parameter in pairing code");
                    }
                    secret = Some(value.into_owned());
                }
                "addr" => addrs.push(value.parse().context("bad address")?),
                "r" => {
                    if relay.is_some() {
                        bail!("duplicate r parameter in pairing code");
                    }
                    relay = Some(value.into_owned());
                }
                "ca" => {
                    if relay_ca.is_some() {
                        bail!("duplicate ca parameter in pairing code");
                    }
                    let der = data_encoding::BASE64URL_NOPAD
                        .decode(value.as_bytes())
                        .context("bad relay ca in pairing code")?;
                    relay_ca = Some(der);
                }
                _ => {}
            }
        }
        if version.as_deref() != Some("2") {
            bail!("unsupported pairing code version (expected v=2)");
        }
        Ok(Self {
            id: id.ok_or_else(|| anyhow!("pairing code has no host id"))?,
            name: name.unwrap_or_default(),
            secret: secret.ok_or_else(|| anyhow!("pairing code has no secret"))?,
            addrs,
            relay,
            relay_ca,
        })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum OfferState {
    Open,
    Pending {
        remote: EndpointId,
        label: String,
        serves: bool,
        requested_at: u64,
    },
    Approved {
        remote: EndpointId,
        label: String,
        serves: bool,
    },
    Committing {
        remote: EndpointId,
        label: String,
        serves: bool,
    },
    Committed {
        remote: EndpointId,
        label: String,
        epoch: u64,
    },
    Done {
        remote: EndpointId,
        label: String,
        epoch: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PairingFile {
    secret: String,
    expires: u64,
    label: String,
    failures: u32,
    state: OfferState,
}

impl PairingFile {
    fn read(state: &StateDir) -> Result<Option<Self>> {
        let Some(bytes) = read_private(&state.path(PAIRING_FILE))? else {
            return Ok(None);
        };
        Ok(Some(serde_json::from_slice(&bytes).context("parsing pairing.json")?))
    }

    fn write(&self, state: &StateDir) -> Result<()> {
        let bytes = serde_json::to_vec(self).context("serializing pairing.json")?;
        write_private(&state.path(PAIRING_FILE), &bytes)
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct JoinRequest {
    secret: String,
    label: String,
    serves: bool,
}

#[derive(Debug, Serialize, Deserialize)]
struct JoinReply {
    status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    total_entries: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct JoinEntryChunk {
    entry: SignedEntry,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn remove_file(state: &StateDir, name: &str) -> Result<()> {
    match std::fs::remove_file(state.path(name)) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.into()),
    }
}

/// Written before sending an admission. Survives cancellation, expiry and process death; an
/// absent member alone is not proof of cancellation while this epoch is still open.
#[derive(Serialize, Deserialize, PartialEq)]
struct Submission {
    swarm_id: EndpointId,
    remote: EndpointId,
    label: String,
    epoch: u64,
}

impl Submission {
    fn read(state: &StateDir) -> Result<Option<Self>> {
        read_private(&state.path(OUTCOME_FILE))?
            .map(|bytes| serde_json::from_slice(&bytes).context("parsing pending admission"))
            .transpose()
    }
}

fn require_no_submission(state: &StateDir) -> Result<()> {
    if Submission::read(state)?.is_some() {
        bail!("Join approval already submitted. Refresh Members or run cterm-net offer-reconcile to confirm the outcome.");
    }
    Ok(())
}

fn remove_if_secret_matches(state: &StateDir, secret: &str) -> Result<()> {
    state.with_lock(PAIRING_LOCK, || {
        if let Some(offer) = PairingFile::read(state)?
            && constant_time_eq(offer.secret.as_bytes(), secret.as_bytes())
        {
            remove_file(state, PAIRING_FILE)?;
        }
        Ok(())
    })
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// Creates a new `v=2` join offer (replacing any earlier one) and returns its code.
/// Requires this machine to be enrolled in a swarm (`swarm.log`) and `serve-addrs` to be present.
pub fn offer(state: &StateDir, label: &str, ttl: Duration) -> Result<PairingCode> {
    let addrs: Vec<SocketAddr> = read_private(&state.path("serve-addrs"))?
        .map(|bytes| {
            String::from_utf8_lossy(&bytes)
                .lines()
                .filter_map(|l| l.trim().parse().ok())
                .take(8)
                .collect()
        })
        .unwrap_or_default();
    if addrs.is_empty() {
        bail!("remote access is not running on this machine (no serve-addrs)");
    }
    offer_with_addrs(state, label, ttl, addrs)
}

/// Creates a new `v=2` join offer using explicit direct addresses (e.g. from a temporary
/// pairing-only endpoint when this device is not hosting terminals).
pub fn offer_with_addrs(
    state: &StateDir,
    label: &str,
    ttl: Duration,
    addrs: Vec<SocketAddr>,
) -> Result<PairingCode> {
    let _ = load_state_swarm(state)?
        .ok_or_else(|| anyhow!("this machine is not enrolled in a swarm (swarm.log is missing)"))?;
    let relay = state.relay()?.map(|u| u.to_string());
    let relay_ca = state.relay_ca()?;
    if addrs.is_empty() && (relay.is_none() || relay_ca.is_none()) {
        bail!("no listen addresses or relay available for join offer");
    }
    let mut secret = [0u8; 16];
    getrandom::fill(&mut secret).map_err(|err| anyhow!("random secret: {err}"))?;
    let secret = HEXLOWER.encode(&secret);
    let label = sanitize_label(label);
    let file = PairingFile {
        secret: secret.clone(),
        expires: now() + ttl.as_secs(),
        label: label.clone(),
        failures: 0,
        state: OfferState::Open,
    };
    state.with_lock(PAIRING_LOCK, || {
        require_no_submission(state)?;
        file.write(state)
    })?;
    Ok(PairingCode { id: state.node_key()?.public(), name: label, secret, addrs, relay, relay_ca })
}

/// A successful cancel excludes even a sender still establishing its TLS connection.
pub fn cancel_offer(state: &StateDir) -> Result<()> {
    state.with_lock(PAIRING_LOCK, || {
        remove_file(state, PAIRING_FILE)?;
        require_no_submission(state)
    })
}

/// Stop retries and resolve an interrupted submission against the relay's ordered log.
pub async fn reconcile_offer(state: &StateDir) -> Result<Option<(EndpointId, String, bool)>> {
    let Some(pending) = state.with_lock(PAIRING_LOCK, || {
        let pending = Submission::read(state)?;
        if pending.is_some() {
            remove_file(state, PAIRING_FILE)?;
        }
        Ok(pending)
    })? else {
        return Ok(None);
    };

    let client = ControlClient::from_state(state)?;
    let mut current = client.pull(state, IO_TIMEOUT).await?;
    if current.swarm_id != pending.swarm_id {
        bail!("pending admission belongs to a different mesh");
    }
    if current.epoch < pending.epoch {
        // A request may still be in transit. Occupy its slot with unchanged membership;
        // if the admission won instead, the 409 rebase observes it and stops.
        let key = state.node_key()?;
        current = client.commit_with_rebase(state, IO_TIMEOUT, |cur| {
            if cur.swarm_id != pending.swarm_id {
                bail!("mesh changed during admission reconciliation");
            }
            if cur.epoch >= pending.epoch {
                return Ok(None);
            }
            if cur.epoch + 1 != pending.epoch {
                bail!("relay has not reached the parent of the pending admission");
            }
            Ok(Some(swarm::propose_barrier(cur, &key)?))
        }).await?;
    }
    state.with_lock(PAIRING_LOCK, || {
        if Submission::read(state)?.as_ref() == Some(&pending) {
            remove_file(state, OUTCOME_FILE)?;
        }
        Ok(())
    })?;
    Ok(Some((pending.remote, pending.label, current.is_member(&pending.remote))))
}

/// Approves or rejects a pending join request bound to `(secret, remote)`.
/// Rejecting immediately burns `pairing.json`.
pub fn decide_offer(
    state: &StateDir,
    secret: &str,
    remote: EndpointId,
    approve: bool,
) -> Result<()> {
    state.with_lock(PAIRING_LOCK, || {
        let Some(mut offer) = PairingFile::read(state)? else {
            bail!("no active pairing offer");
        };
        if !constant_time_eq(offer.secret.as_bytes(), secret.as_bytes()) {
            bail!("pairing offer secret does not match");
        }
        if offer.expires <= now() {
            remove_file(state, PAIRING_FILE)?;
            bail!("pairing offer expired");
        }
        match offer.state {
            OfferState::Pending { remote: r, label, serves, .. } if r == remote => {
                if approve {
                    offer.state = OfferState::Approved { remote, label, serves };
                    offer.write(state)?;
                } else {
                    remove_file(state, PAIRING_FILE)?;
                }
                Ok(())
            }
            _ => bail!("no matching pending join request for {remote}"),
        }
    })
}

/// Waits on the offer identified by `secret`, invoking `on_pending` when a joiner arrives.
/// Returns `Ok(Some((id, label)))` when the join finishes (`Done`), or `Ok(None)` when
/// cancelled, rejected, replaced, or expired.
pub async fn wait_offer(
    state: &StateDir,
    secret: &str,
    mut on_pending: impl FnMut(EndpointId, &str, bool),
) -> Result<Option<(EndpointId, String)>> {
    let mut reported_pending: Option<EndpointId> = None;
    loop {
        let step = state.with_lock(PAIRING_LOCK, || {
            let Some(offer) = PairingFile::read(state)? else {
                return Ok(WaitStep::Gone);
            };
            if !constant_time_eq(offer.secret.as_bytes(), secret.as_bytes()) {
                return Ok(WaitStep::Gone);
            }
            if offer.expires <= now() {
                remove_file(state, PAIRING_FILE)?;
                return Ok(WaitStep::Gone);
            }
            match offer.state {
                OfferState::Done { remote, label, .. } => {
                    remove_file(state, OUTCOME_FILE)?;
                    remove_file(state, PAIRING_FILE)?;
                    Ok(WaitStep::Done(remote, label))
                }
                OfferState::Pending { remote, label, serves, .. } => {
                    Ok(WaitStep::Pending(remote, label, serves))
                }
                _ => Ok(WaitStep::Continue),
            }
        })?;
        match step {
            WaitStep::Gone => return Ok(None),
            WaitStep::Done(id, label) => return Ok(Some((id, label))),
            WaitStep::Pending(id, label, serves) => {
                if reported_pending != Some(id) {
                    reported_pending = Some(id);
                    on_pending(id, &label, serves);
                }
            }
            WaitStep::Continue => {}
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

enum WaitStep {
    Gone,
    Done(EndpointId, String),
    Pending(EndpointId, String, bool),
    Continue,
}

enum AcceptAction {
    Denied { sleep_backoff: bool },
    Busy,
    ResendCommitted { label: String, epoch: u64 },
    RecoverCommitting { label: String, serves: bool },
    WaitApproval,
}

async fn read_line_limited<R: AsyncBufReadExt + Unpin>(
    reader: &mut R,
    max_bytes: usize,
    timeout: Duration,
) -> Result<Option<String>> {
    let mut buf = Vec::new();
    let res = tokio::time::timeout(timeout, async {
        let mut limited = reader.take((max_bytes + 1) as u64);
        limited.read_until(b'\n', &mut buf).await
    })
    .await
    .map_err(|_| anyhow!("timed out reading pairing line"))??;
    if res == 0 {
        return Ok(None);
    }
    if buf.len() > max_bytes {
        bail!("pairing message exceeds {max_bytes} bytes");
    }
    Ok(Some(String::from_utf8(buf).context("pairing line is not UTF-8")?.trim().to_string()))
}

async fn send_reply(send: &mut iroh::endpoint::SendStream, reply: &JoinReply) -> Result<()> {
    let line = format!("{}\n", serde_json::to_string(reply)?);
    send.write_all(line.as_bytes()).await?;
    Ok(())
}

/// Host side of a `v=2` swarm join exchange.
pub async fn accept(state: &StateDir, conn: Connection) -> Result<()> {
    let remote = conn.remote_id();
    let (mut send, recv) = tokio::time::timeout(IO_TIMEOUT, conn.accept_bi())
        .await
        .map_err(|_| anyhow!("timed out accepting pairing stream"))??;
    let mut reader = BufReader::new(recv);
    let Some(line) = read_line_limited(&mut reader, MAX_REQUEST_LINE, IO_TIMEOUT).await? else {
        return Ok(());
    };
    let req: JoinRequest = match serde_json::from_str(&line) {
        Ok(r) => r,
        Err(_) => {
            let _ = send_reply(
                &mut send,
                &JoinReply { status: "denied".into(), total_entries: None, message: Some("bad request".into()) },
            )
            .await;
            let _ = send.finish();
            return Ok(());
        }
    };
    let req_label = sanitize_label(&req.label);
    let my_secret = req.secret.clone();

    let action = state.with_lock(PAIRING_LOCK, || {
        let Some(mut offer) = PairingFile::read(state)? else {
            return Ok(AcceptAction::Denied { sleep_backoff: true });
        };
        if offer.expires <= now() {
            remove_file(state, PAIRING_FILE)?;
            return Ok(AcceptAction::Denied { sleep_backoff: false });
        }
        if !constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes()) {
            offer.failures += 1;
            if offer.failures >= MAX_FAILURES {
                remove_file(state, PAIRING_FILE)?;
            } else {
                offer.write(state)?;
            }
            return Ok(AcceptAction::Denied { sleep_backoff: true });
        }
        match offer.state.clone() {
            OfferState::Open => {
                offer.state = OfferState::Pending {
                    remote,
                    label: req_label.clone(),
                    serves: req.serves,
                    requested_at: now(),
                };
                offer.write(state)?;
                Ok(AcceptAction::WaitApproval)
            }
            OfferState::Pending { remote: r, .. } | OfferState::Approved { remote: r, .. } => {
                if r == remote {
                    Ok(AcceptAction::WaitApproval)
                } else {
                    Ok(AcceptAction::Busy)
                }
            }
            OfferState::Committing { remote: r, label, serves } => {
                if r == remote {
                    Ok(AcceptAction::RecoverCommitting { label, serves })
                } else {
                    Ok(AcceptAction::Busy)
                }
            }
            OfferState::Committed { remote: r, label, epoch }
            | OfferState::Done { remote: r, label, epoch } => {
                if r == remote {
                    Ok(AcceptAction::ResendCommitted { label, epoch })
                } else {
                    Ok(AcceptAction::Denied { sleep_backoff: false })
                }
            }
        }
    })?;

    let (commit_label, commit_epoch) = match action {
        AcceptAction::Denied { sleep_backoff } => {
            if sleep_backoff {
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            send_reply(&mut send, &JoinReply { status: "denied".into(), total_entries: None, message: None }).await?;
            let _ = send.finish();
            let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
            return Ok(());
        }
        AcceptAction::Busy => {
            send_reply(&mut send, &JoinReply { status: "busy".into(), total_entries: None, message: None }).await?;
            let _ = send.finish();
            let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
            return Ok(());
        }
        AcceptAction::ResendCommitted { label, epoch } => (label, epoch),
        AcceptAction::RecoverCommitting { label, serves } => {
            let Some(epoch) = recover_or_commit(state, &my_secret, remote, &label, serves).await? else {
                send_reply(&mut send, &JoinReply { status: "denied".into(), total_entries: None, message: None }).await?;
                let _ = send.finish();
                let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
                return Ok(());
            };
            (label, epoch)
        }
        AcceptAction::WaitApproval => {
            let deadline = tokio::time::Instant::now() + APPROVAL_WAIT_TIMEOUT;
            let claimed = loop {
                enum Claim {
                    Wait,
                    Denied,
                    AlreadyCommitted(String, u64),
                    Claimed(String, bool),
                }
                let claim = state.with_lock(PAIRING_LOCK, || {
                    let Some(mut offer) = PairingFile::read(state)? else {
                        return Ok(Claim::Denied);
                    };
                    if !constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes())
                        || offer.expires <= now()
                    {
                        return Ok(Claim::Denied);
                    }
                    match offer.state.clone() {
                        OfferState::Approved { remote: r, label, serves } if r == remote => {
                            offer.state = OfferState::Committing {
                                remote,
                                label: label.clone(),
                                serves,
                            };
                            offer.write(state)?;
                            Ok(Claim::Claimed(label, serves))
                        }
                        OfferState::Committed { remote: r, label, epoch }
                        | OfferState::Done { remote: r, label, epoch }
                            if r == remote =>
                        {
                            Ok(Claim::AlreadyCommitted(label, epoch))
                        }
                        OfferState::Pending { remote: r, .. }
                        | OfferState::Committing { remote: r, .. }
                            if r == remote =>
                        {
                            Ok(Claim::Wait)
                        }
                        _ => Ok(Claim::Denied),
                    }
                })?;
                match claim {
                    Claim::Claimed(label, serves) => break Some((label, serves, None)),
                    Claim::AlreadyCommitted(label, epoch) => break Some((label, false, Some(epoch))),
                    Claim::Denied => break None,
                    Claim::Wait => {
                        if tokio::time::Instant::now() >= deadline {
                            let _ = remove_if_secret_matches(state, &my_secret);
                            break None;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                    }
                }
            };
            let Some((label, serves, maybe_epoch)) = claimed else {
                send_reply(&mut send, &JoinReply { status: "denied".into(), total_entries: None, message: None }).await?;
                let _ = send.finish();
                let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
                return Ok(());
            };
            if let Some(ep) = maybe_epoch {
                (label, ep)
            } else {
                let Some(ep) = commit_and_mark(state, &my_secret, remote, &label, serves).await? else {
                    send_reply(&mut send, &JoinReply { status: "denied".into(), total_entries: None, message: None }).await?;
                    let _ = send.finish();
                    let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
                    return Ok(());
                };
                (label, ep)
            }
        }
    };

    // A lost ACK is not a continuing entitlement to membership history. Authorize the
    // exact snapshot we send, even on Committed/Done retries and racing claims.
    let client = ControlClient::from_state(state)?;
    let verified = match client.freshness_check(state, Some(remote), IO_TIMEOUT).await {
        Ok((verified, _)) => verified,
        Err(ControlError::PeerRevoked(_) | ControlError::Revoked(_)) => {
            remove_if_secret_matches(state, &my_secret)?;
            send_reply(&mut send, &JoinReply { status: "denied".into(), total_entries: None, message: None }).await?;
            let _ = send.finish();
            let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
            return Ok(());
        }
        Err(err) => return Err(err.into()),
    };
    send_reply(
        &mut send,
        &JoinReply {
            status: "ok".into(),
            total_entries: Some(verified.entries.len()),
            message: None,
        },
    )
    .await?;
    for entry in &verified.entries {
        let line = format!("{}\n", serde_json::to_string(&JoinEntryChunk { entry: entry.clone() })?);
        send.write_all(line.as_bytes()).await?;
    }
    let _ = send.finish();

    if let Ok(Some(ack)) = read_line_limited(&mut reader, 64, IO_TIMEOUT).await
        && ack == "ack"
    {
        let _ = state.with_lock(PAIRING_LOCK, || {
            if let Some(mut offer) = PairingFile::read(state)?
                && constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes())
            {
                offer.state = OfferState::Done {
                    remote,
                    label: commit_label.clone(),
                    epoch: commit_epoch,
                };
                offer.write(state)?;
            }
            Ok(())
        });
        conn.close(0u32.into(), b"");
        return Ok(());
    }
    let _ = tokio::time::timeout(Duration::from_secs(2), conn.closed()).await;
    Ok(())
}

async fn recover_or_commit(
    state: &StateDir,
    my_secret: &str,
    remote: EndpointId,
    label: &str,
    serves: bool,
) -> Result<Option<u64>> {
    let self_id = state.node_key()?.public();
    let client = ControlClient::from_state(state)?;
    let verified = client.pull(state, IO_TIMEOUT).await?;
    if verified.is_member(&remote) && verified.admission_signers.get(&remote) == Some(&self_id) {
        let still_ours = state.with_lock(PAIRING_LOCK, || {
            if let Some(mut offer) = PairingFile::read(state)?
                && constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes())
            {
                offer.state = OfferState::Committed {
                    remote,
                    label: label.to_string(),
                    epoch: verified.epoch,
                };
                offer.write(state)?;
                return Ok(true);
            }
            Ok(false)
        })?;
        return Ok(still_ours.then_some(verified.epoch));
    }
    // Recheck under pairing.lock before submitting a new admission so a cancellation that occurred
    // while querying the relay cannot be overridden by a recovery commit.
    let still_committing = state.with_lock(PAIRING_LOCK, || {
        Ok(matches!(
            PairingFile::read(state)?,
            Some(offer)
                if constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes())
                    && offer.expires > now()
                    && matches!(offer.state, OfferState::Committing { remote: r, .. } if r == remote)
        ))
    })?;
    if !still_committing {
        return Ok(None);
    }
    commit_and_mark(state, my_secret, remote, label, serves).await
}

async fn commit_and_mark(
    state: &StateDir,
    my_secret: &str,
    remote: EndpointId,
    label: &str,
    serves: bool,
) -> Result<Option<u64>> {
    let key = state.node_key()?;
    let client = ControlClient::from_state(state)?;
    let rec = MemberRecord {
        id: remote,
        label: sanitize_label(label),
        role: Role::Admin,
        serves,
    };
    let committed = match client
        .commit_with_rebase_guarded(
            state,
            IO_TIMEOUT,
            |cur| propose_add_member(cur, &key, rec.clone()),
            |cur| state.with_lock(PAIRING_LOCK, || {
                if !matches!(
                    PairingFile::read(state)?,
                    Some(offer)
                        if constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes())
                            && offer.expires > now()
                            && matches!(offer.state, OfferState::Committing { remote: r, .. } if r == remote)
                ) {
                    bail!("pairing offer was cancelled before commit submission");
                }
                let epoch = cur.epoch + 1;
                if Submission::read(state)?.is_some_and(|s| s.epoch >= epoch) {
                    return Ok(());
                }
                let submission = Submission {
                    swarm_id: cur.swarm_id,
                    remote,
                    label: rec.label.clone(),
                    epoch,
                };
                write_private(&state.path(OUTCOME_FILE), &serde_json::to_vec(&submission)?)
            }),
        )
        .await
    {
        Ok(v) => v,
        Err(ControlError::Revoked(msg)) => {
            eprintln!("cterm-net: swarm join commit refused: {msg}");
            let _ = remove_if_secret_matches(state, my_secret);
            return Ok(None);
        }
        Err(err) => {
            // Ambiguous transport/timeout error: the relay may have durably committed the entry
            // before dropping the response. Preserve `Committing` state in `pairing.json` so a
            // retry by the same EndpointId reconciles against relay history idempotently.
            eprintln!("cterm-net: swarm join commit outcome ambiguous (preserving recovery state): {err}");
            return Ok(None);
        }
    };
    let still_ours = state.with_lock(PAIRING_LOCK, || {
        if let Some(mut offer) = PairingFile::read(state)?
            && constant_time_eq(offer.secret.as_bytes(), my_secret.as_bytes())
        {
            offer.state = OfferState::Committed {
                remote,
                label: rec.label.clone(),
                epoch: committed.epoch,
            };
            offer.write(state)?;
            return Ok(true);
        }
        Ok(false)
    })?;
    Ok(still_ours.then_some(committed.epoch))
}

/// Device side: connects directly (`Relay::Off`) to the inviter's pinned `EndpointId`, sends
/// `{ secret, label, serves }`, verifies the committed `swarm.log` and admission signer,
/// installs swarm state, and sends `"ack\n"`.
pub async fn join(
    state: Arc<StateDir>,
    code: &PairingCode,
    label: &str,
    serves: bool,
    expect_id: Option<EndpointId>,
) -> Result<Option<VerifiedSwarm>> {
    if state.path("swarm.log").exists() {
        bail!("this machine is already in a swarm");
    }
    if let Some(expected) = expect_id
        && code.id != expected
    {
        bail!("pairing code host id {} does not match expected inviter {}", code.id, expected);
    }
    let custom_relay = match (&code.relay, &code.relay_ca) {
        (Some(raw_url), Some(ca)) => {
            let parsed: iroh::RelayUrl = raw_url.parse().context("bad relay url in pairing code")?;
            Some((parsed, ca.clone()))
        }
        _ => None,
    };
    if code.addrs.is_empty() && custom_relay.is_none() {
        bail!("the pairing code has no address or relay to reach the host at");
    }
    let self_id = state.node_key()?.public();
    let relay_addr = custom_relay.as_ref().map(|(url, _)| url.clone());
    let endpoint = endpoint::bind_with_relay(&state, &[], custom_relay).await?;
    let mut transport_addrs: Vec<iroh::TransportAddr> =
        code.addrs.iter().map(|a| iroh::TransportAddr::Ip(*a)).collect();
    if let Some(url) = relay_addr {
        transport_addrs.push(iroh::TransportAddr::Relay(url));
    }
    let addr = EndpointAddr::new(code.id).with_addrs(transport_addrs);
    let conn = tokio::time::timeout(Duration::from_secs(15), endpoint.connect(addr, PAIR_ALPN))
        .await
        .map_err(|_| anyhow!("the host did not answer (direct or via relay)"))??;
    if conn.remote_id() != code.id {
        conn.close(1u32.into(), b"peer id mismatch");
        endpoint.close().await;
        bail!("connected peer does not match pairing code host id");
    }
    let (mut send, recv) = conn.open_bi().await?;
    let req = JoinRequest {
        secret: code.secret.clone(),
        label: sanitize_label(label),
        serves,
    };
    let req_line = format!("{}\n", serde_json::to_string(&req)?);
    send.write_all(req_line.as_bytes()).await?;

    let mut reader = BufReader::new(recv);
    let reply_line = read_line_limited(&mut reader, MAX_REQUEST_LINE, APPROVAL_WAIT_TIMEOUT + IO_TIMEOUT)
        .await
        .context("reading pairing reply")?;
    let Some(reply_line) = reply_line else {
        conn.close(0u32.into(), b"");
        endpoint.close().await;
        return Ok(None);
    };
    let reply: JoinReply = serde_json::from_str(&reply_line).context("parsing pairing reply")?;
    if reply.status != "ok" {
        conn.close(0u32.into(), b"");
        endpoint.close().await;
        return Ok(None);
    }
    let total_entries = reply
        .total_entries
        .filter(|&n| n > 0)
        .ok_or_else(|| anyhow!("host reply missing total_entries"))?;
    let mut entries = Vec::with_capacity(total_entries.min(4096));
    for _ in 0..total_entries {
        let chunk_line = read_line_limited(&mut reader, MAX_ENTRY_LINE, IO_TIMEOUT)
            .await
            .context("reading swarm log entry chunk")?
            .ok_or_else(|| anyhow!("unexpected EOF reading swarm log entry chunk"))?;
        let chunk: JoinEntryChunk =
            serde_json::from_str(&chunk_line).context("parsing swarm log entry chunk")?;
        entries.push(chunk.entry);
    }
    let log_bytes = serialize_log(&entries)?;
    let verified = swarm::verify_log(&log_bytes, None).context("verifying returned swarm.log")?;
    if verified.admission_signers.get(&self_id) != Some(&code.id) {
        conn.close(1u32.into(), b"admission signer mismatch");
        endpoint.close().await;
        bail!("returned swarm.log was not signed by the inviting host");
    }
    let Some(me) = verified.members.get(&self_id) else {
        conn.close(1u32.into(), b"self not in swarm");
        endpoint.close().await;
        bail!("this device is not an active member of the returned swarm.log");
    };
    if me.role != Role::Admin || me.serves != serves {
        conn.close(1u32.into(), b"admission attributes mismatch");
        endpoint.close().await;
        bail!(
            "inviter returned mismatched admission attributes (expected role=admin serves={serves}, got role={:?} serves={})",
            me.role,
            me.serves
        );
    }
    let installed = install_verified_log_expecting(&state, &log_bytes, Some(self_id))?;
    let _ = send.write_all(b"ack\n").await;
    let _ = send.finish();
    let _ = tokio::time::timeout(Duration::from_secs(2), conn.closed()).await;
    conn.close(0u32.into(), b"");
    endpoint.close().await;
    Ok(Some(installed))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn code_round_trips() {
        let code = PairingCode {
            id: iroh::SecretKey::generate().public(),
            name: "home mac & co".into(),
            secret: "00ff".into(),
            addrs: vec!["192.168.1.5:41641".parse().unwrap(), "[fe80::1]:9".parse().unwrap()],
            relay: Some("https://203.0.113.10:40000/".into()),
            relay_ca: Some(vec![0x30, 0x82, 0x01, 0x0a]),
        };
        let encoded = code.encode();
        assert!(encoded.contains("v=2"));
        assert!(encoded.contains("&r="));
        assert!(encoded.contains("&ca="));
        assert_eq!(PairingCode::decode(&encoded).unwrap(), code);
        assert!(PairingCode::decode("cterm://pair?v=1&id=abc&s=00").is_err());

        // Duplicate id, v, s, name, r, or ca parameters must be rejected.
        let id2 = iroh::SecretKey::generate().public();
        assert!(PairingCode::decode(&format!("{encoded}&id={id2}")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&v=2")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&s=1122")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&name=other")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&r=https://1.2.3.4:40000")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&ca=AA")).is_err());
    }
}
