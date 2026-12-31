//! Swarm join offers (`v=2`, relay-only over pinned TLS 1.3 HTTPS control plane): single atomic
//! `pairing.json` state machine under `pairing.lock`, monotonic `pairing-seq`, explicit
//! confirmation bound to `(secret, EndpointId)`, offer-fenced commit, and bounded recovery.

use std::{
    future::Future,
    pin::Pin,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::HEXLOWER;
use iroh::EndpointId;
use serde::{Deserialize, Serialize};

use crate::{
    control::{
        ControlClient, ControlError, JoinSubmitStatus, JoinWaitStatus, OfferWaitStatus,
        RegisterOfferOutcome,
    },
    state::{StateDir, read_private, sanitize_label, write_private},
    swarm::{
        self, MemberRecord, Role, VerifiedSwarm, install_verified_log_expecting, load_state_swarm,
        propose_add_member, serialize_log,
    },
};

/// How long an offer stays valid.
pub const OFFER_TTL: Duration = Duration::from_secs(10 * 60);
const APPROVAL_WAIT_TIMEOUT: Duration = Duration::from_secs(60);
/// Small slack past `APPROVAL_WAIT_TIMEOUT` so the relay's `PENDING_APPROVAL_TTL` cutoff has
/// definitely elapsed before the joiner treats a final `403` as permanent non-membership.
const WAIT_CUTOFF_SLACK: Duration = Duration::from_secs(2);
const IO_TIMEOUT: Duration = Duration::from_secs(10);
const SUBMIT_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(3);

const PAIRING_FILE: &str = "pairing.json";
const PAIRING_LOCK: &str = "pairing.lock";
const PAIRING_SEQ_FILE: &str = "pairing-seq";
const OUTCOME_FILE: &str = "pairing-outcome.json";

/// Compact `v=2` join code: inviter identity, display name, CSPRNG secret, and pinned relay info.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingCode {
    pub id: EndpointId,
    pub name: String,
    pub secret: String,
    pub relay: String,
    pub relay_ca: Vec<u8>,
}

impl PairingCode {
    pub fn encode(&self) -> String {
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        query.append_pair("v", "2");
        query.append_pair("id", &self.id.to_string());
        query.append_pair("name", &self.name);
        query.append_pair("s", &self.secret);
        query.append_pair("r", &self.relay);
        query.append_pair("ca", &data_encoding::BASE64URL_NOPAD.encode(&self.relay_ca));
        format!("cterm://pair?{}", query.finish())
    }

    pub fn decode(code: &str) -> Result<Self> {
        let url = url::Url::parse(code.trim()).context("not a pairing code")?;
        if url.scheme() != "cterm" || url.host_str() != Some("pair") {
            bail!("not a pairing code");
        }
        let (mut id, mut name, mut secret) = (None, None, None);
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
                    if der.is_empty() {
                        bail!("empty relay ca in pairing code");
                    }
                    relay_ca = Some(der);
                }
                _ => {}
            }
        }
        if version.as_deref() != Some("2") {
            bail!("unsupported pairing code version (expected v=2)");
        }
        let relay = relay
            .filter(|r| !r.is_empty())
            .ok_or_else(|| anyhow!("pairing code has no relay url"))?;
        let relay_ca = relay_ca.ok_or_else(|| anyhow!("pairing code has no relay ca"))?;
        Ok(Self {
            id: id.ok_or_else(|| anyhow!("pairing code has no host id"))?,
            name: name.unwrap_or_default(),
            secret: secret.ok_or_else(|| anyhow!("pairing code has no secret"))?,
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
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PairingFile {
    secret: String,
    seq: u64,
    expires: u64,
    label: String,
    state: OfferState,
}

impl PairingFile {
    fn read(state: &StateDir) -> Result<Option<Self>> {
        let Some(bytes) = read_private(&state.path(PAIRING_FILE))? else {
            return Ok(None);
        };
        match serde_json::from_slice(&bytes) {
            Ok(parsed) => Ok(Some(parsed)),
            Err(_) => {
                // Obsolete pre-cutover pairing.json format: discard cleanly without touching
                // pairing-outcome.json.
                let _ = remove_file(state, PAIRING_FILE);
                Ok(None)
            }
        }
    }

    fn write(&self, state: &StateDir) -> Result<()> {
        let bytes = serde_json::to_vec(self).context("serializing pairing.json")?;
        write_private(&state.path(PAIRING_FILE), &bytes)
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn secret_hash_hex(secret: &str) -> String {
    blake3::hash(secret.as_bytes()).to_hex().to_string()
}

fn remove_file(state: &StateDir, name: &str) -> Result<()> {
    match std::fs::remove_file(state.path(name)) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.into()),
    }
}

/// Allocates the next monotonic local offer sequence number. Caller MUST hold `PAIRING_LOCK`.
fn next_offer_seq(state: &StateDir) -> Result<u64> {
    let cur = match read_private(&state.path(PAIRING_SEQ_FILE))? {
        Some(bytes) if bytes.len() == 8 => u64::from_le_bytes(bytes.try_into().unwrap()),
        _ => 0,
    };
    let next = cur.checked_add(1).ok_or_else(|| anyhow!("pairing-seq overflow"))?;
    write_private(&state.path(PAIRING_SEQ_FILE), &next.to_le_bytes())?;
    Ok(next)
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

fn matches_offer(offer: &PairingFile, secret: &str, seq: u64) -> bool {
    offer.seq == seq && constant_time_eq(offer.secret.as_bytes(), secret.as_bytes())
}

fn remove_if_matches(state: &StateDir, secret: &str, seq: u64) -> Result<()> {
    state.with_lock(PAIRING_LOCK, || {
        if let Some(offer) = PairingFile::read(state)?
            && matches_offer(&offer, secret, seq)
        {
            remove_file(state, PAIRING_FILE)?;
        }
        Ok(())
    })
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// Creates a new `v=2` join offer (replacing any earlier one), registers it on the relay's
/// control plane, and returns its code. Does not require `cterm-net serve` to be running.
pub async fn offer(state: &StateDir, label: &str, ttl: Duration) -> Result<PairingCode> {
    let verified = load_state_swarm(state)?
        .ok_or_else(|| anyhow!("this machine is not enrolled in a swarm (swarm.log is missing)"))?;
    let relay = verified.relay.url.to_string();
    let relay_ca = verified.relay.ca_der()?;
    let client = ControlClient::from_swarm(state, &verified)?;

    let mut secret_bytes = [0u8; 16];
    getrandom::fill(&mut secret_bytes).map_err(|err| anyhow!("random secret: {err}"))?;
    let secret = HEXLOWER.encode(&secret_bytes);
    let secret_hash = secret_hash_hex(&secret);
    let label = sanitize_label(label);

    let seq = state.with_lock(PAIRING_LOCK, || {
        require_no_submission(state)?;
        let seq = next_offer_seq(state)?;
        let file = PairingFile {
            secret: secret.clone(),
            seq,
            expires: now() + ttl.as_secs(),
            label: label.clone(),
            state: OfferState::Open,
        };
        file.write(state)?;
        Ok(seq)
    })?;

    match client.register_join_offer(&secret_hash, ttl, seq, IO_TIMEOUT).await {
        Ok(RegisterOfferOutcome::Registered) => Ok(PairingCode {
            id: state.node_key()?.public(),
            name: label,
            secret,
            relay,
            relay_ca,
        }),
        Ok(RegisterOfferOutcome::Superseded) => {
            let _ = remove_if_matches(state, &secret, seq);
            bail!("join offer was superseded by a newer offer");
        }
        Err(err) => {
            let _ = remove_if_matches(state, &secret, seq);
            Err(err.into())
        }
    }
}

/// Cancels any active join offer locally and best-effort on the relay.
pub async fn cancel_offer(state: &StateDir) -> Result<()> {
    cancel_offer_matching(state, None).await
}

/// Cancels the active join offer if `expected_secret` is `None` or matches the active offer's
/// secret. A mismatched `expected_secret` returns `Ok(())` without touching disk or the relay.
pub async fn cancel_offer_matching(
    state: &StateDir,
    expected_secret: Option<&str>,
) -> Result<()> {
    let to_cancel = state.with_lock(PAIRING_LOCK, || {
        let existing = PairingFile::read(state)?;
        if let Some(expected) = expected_secret {
            let matched = existing
                .as_ref()
                .is_some_and(|f| constant_time_eq(f.secret.as_bytes(), expected.as_bytes()));
            if !matched {
                return Ok(None);
            }
        }
        remove_file(state, PAIRING_FILE)?;
        require_no_submission(state)?;
        match existing {
            Some(file) => {
                let cancel_seq = next_offer_seq(state)?;
                Ok(Some((secret_hash_hex(&file.secret), cancel_seq)))
            }
            None => Ok(None),
        }
    })?;

    if let Some((secret_hash, cancel_seq)) = to_cancel
        && let Ok(client) = ControlClient::from_state(state)
    {
        let _ = client
            .cancel_join_offer(&secret_hash, cancel_seq, Duration::from_secs(2))
            .await;
    }
    Ok(())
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
        current = client
            .commit_with_rebase(state, IO_TIMEOUT, |cur| {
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
            })
            .await?;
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
            OfferState::Pending { remote: r, label, serves, requested_at } if r == remote => {
                if requested_at.saturating_add(APPROVAL_WAIT_TIMEOUT.as_secs()) <= now() {
                    remove_file(state, PAIRING_FILE)?;
                    bail!("pending join request expired");
                }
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

/// Drives the offer identified by `secret` against the relay control plane, invoking `on_pending`
/// (outside `PAIRING_LOCK`) when a joiner arrives.
/// Returns `Ok(Some((id, label)))` when admitted, or `Ok(None)` when cancelled, rejected,
/// replaced, or expired.
pub async fn wait_offer(
    state: &StateDir,
    secret: &str,
    mut on_pending: impl FnMut(EndpointId, &str, bool),
) -> Result<Option<(EndpointId, String)>> {
    let my_seq = match state.with_lock(PAIRING_LOCK, || {
        Ok(PairingFile::read(state)?
            .filter(|o| constant_time_eq(o.secret.as_bytes(), secret.as_bytes()))
            .map(|o| o.seq))
    })? {
        Some(seq) => seq,
        None => return Ok(None),
    };

    let secret_hash = secret_hash_hex(secret);
    let client = ControlClient::from_state(state)?;
    let mut reported_pending: Option<EndpointId> = None;
    let mut open_wait: Option<
        Pin<Box<dyn Future<Output = Result<OfferWaitStatus, ControlError>> + Send>>,
    > = None;

    enum LocalStep {
        Absent,
        Replaced,
        Expired(u64),
        Open,
        Pending { remote: EndpointId, label: String, serves: bool },
        CommitNow { remote: EndpointId, label: String, serves: bool },
        RecoverCommit { remote: EndpointId, label: String, serves: bool },
        Committed { remote: EndpointId, label: String },
    }

    loop {
        let step = state.with_lock(PAIRING_LOCK, || {
            let Some(mut offer) = PairingFile::read(state)? else {
                return Ok(LocalStep::Absent);
            };
            if !matches_offer(&offer, secret, my_seq) {
                return Ok(LocalStep::Replaced);
            }
            if offer.expires <= now() {
                remove_file(state, PAIRING_FILE)?;
                let cancel_seq = next_offer_seq(state)?;
                return Ok(LocalStep::Expired(cancel_seq));
            }
            match offer.state.clone() {
                OfferState::Open => Ok(LocalStep::Open),
                OfferState::Pending { remote, label, serves, requested_at } => {
                    if requested_at.saturating_add(APPROVAL_WAIT_TIMEOUT.as_secs()) <= now() {
                        remove_file(state, PAIRING_FILE)?;
                        let cancel_seq = next_offer_seq(state)?;
                        return Ok(LocalStep::Expired(cancel_seq));
                    }
                    Ok(LocalStep::Pending { remote, label, serves })
                }
                OfferState::Approved { remote, label, serves } => {
                    offer.state = OfferState::Committing {
                        remote,
                        label: label.clone(),
                        serves,
                    };
                    offer.write(state)?;
                    Ok(LocalStep::CommitNow { remote, label, serves })
                }
                OfferState::Committing { remote, label, serves } => {
                    Ok(LocalStep::RecoverCommit { remote, label, serves })
                }
                OfferState::Committed { remote, label, .. } => {
                    remove_file(state, OUTCOME_FILE)?;
                    remove_file(state, PAIRING_FILE)?;
                    Ok(LocalStep::Committed { remote, label })
                }
            }
        })?;

        match step {
            LocalStep::Absent => {
                // Local pairing.json disappeared (e.g. decide_offer rejected it): cancel on relay.
                let _ = client
                    .cancel_join_offer(&secret_hash, my_seq, Duration::from_secs(2))
                    .await;
                return Ok(None);
            }
            LocalStep::Replaced => {
                // A newer offer replaced ours on disk; do not touch the relay.
                return Ok(None);
            }
            LocalStep::Expired(cancel_seq) => {
                let _ = client
                    .cancel_join_offer(&secret_hash, cancel_seq, Duration::from_secs(2))
                    .await;
                return Ok(None);
            }
            LocalStep::Committed { remote, label } => {
                return Ok(Some((remote, label)));
            }
            LocalStep::Open => {
                let wait_fut = open_wait.get_or_insert_with(|| {
                    let c = client.clone();
                    let h = secret_hash.clone();
                    Box::pin(async move { c.wait_join_offer(&h, Duration::from_secs(25)).await })
                });
                tokio::select! {
                    res = wait_fut.as_mut() => {
                        open_wait = None;
                        match res {
                            Ok(OfferWaitStatus::Open) => {}
                            Ok(OfferWaitStatus::Pending { id, label, serves }) => {
                                let stored = state.with_lock(PAIRING_LOCK, || {
                                    let Some(mut offer) = PairingFile::read(state)? else {
                                        return Ok(false);
                                    };
                                    if !matches_offer(&offer, secret, my_seq) || offer.expires <= now() {
                                        return Ok(false);
                                    }
                                    if matches!(offer.state, OfferState::Open) {
                                        offer.state = OfferState::Pending {
                                            remote: id,
                                            label: label.clone(),
                                            serves,
                                            requested_at: now(),
                                        };
                                        offer.write(state)?;
                                        return Ok(true);
                                    }
                                    Ok(matches!(offer.state, OfferState::Pending { remote: r, .. } if r == id))
                                })?;
                                // PAIRING_LOCK is released before invoking on_pending.
                                if stored && reported_pending != Some(id) {
                                    reported_pending = Some(id);
                                    on_pending(id, &label, serves);
                                }
                            }
                            Ok(OfferWaitStatus::Gone) | Err(ControlError::Revoked(_)) => {
                                let _ = remove_if_matches(state, secret, my_seq);
                                return Ok(None);
                            }
                            Err(_) => {
                                tokio::time::sleep(Duration::from_millis(500)).await;
                            }
                        }
                    }
                    _ = tokio::time::sleep(Duration::from_millis(200)) => {}
                }
            }
            LocalStep::Pending { remote, label, serves } => {
                open_wait = None;
                if reported_pending != Some(remote) {
                    reported_pending = Some(remote);
                    on_pending(remote, &label, serves);
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            LocalStep::CommitNow { remote, label, serves } => {
                open_wait = None;
                if commit_and_mark(state, secret, my_seq, remote, &label, serves, true)
                    .await?
                    .is_some()
                {
                    state.with_lock(PAIRING_LOCK, || {
                        if let Some(offer) = PairingFile::read(state)?
                            && matches_offer(&offer, secret, my_seq)
                        {
                            remove_file(state, OUTCOME_FILE)?;
                            remove_file(state, PAIRING_FILE)?;
                        }
                        Ok(())
                    })?;
                    return Ok(Some((remote, label)));
                }
            }
            LocalStep::RecoverCommit { remote, label, serves } => {
                open_wait = None;
                if recover_or_commit(state, secret, my_seq, remote, &label, serves)
                    .await?
                    .is_some()
                {
                    state.with_lock(PAIRING_LOCK, || {
                        if let Some(offer) = PairingFile::read(state)?
                            && matches_offer(&offer, secret, my_seq)
                        {
                            remove_file(state, OUTCOME_FILE)?;
                            remove_file(state, PAIRING_FILE)?;
                        }
                        Ok(())
                    })?;
                    return Ok(Some((remote, label)));
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
        }
    }
}

async fn recover_or_commit(
    state: &StateDir,
    my_secret: &str,
    my_seq: u64,
    remote: EndpointId,
    label: &str,
    serves: bool,
) -> Result<Option<u64>> {
    let submission = state.with_lock(PAIRING_LOCK, || Submission::read(state))?;
    let Some(sub) = submission else {
        // No submission was ever sent: recheck under lock and submit fenced commit.
        let still_committing = state.with_lock(PAIRING_LOCK, || {
            Ok(matches!(
                PairingFile::read(state)?,
                Some(offer)
                    if matches_offer(&offer, my_secret, my_seq)
                        && offer.expires > now()
                        && matches!(offer.state, OfferState::Committing { remote: r, .. } if r == remote)
            ))
        })?;
        if !still_committing {
            return Ok(None);
        }
        return commit_and_mark(state, my_secret, my_seq, remote, label, serves, true).await;
    };

    let self_id = state.node_key()?.public();
    let client = ControlClient::from_state(state)?;
    let verified = match client.pull(state, IO_TIMEOUT).await {
        Ok(v) => v,
        Err(ControlError::Revoked(msg)) => {
            eprintln!("cterm-net: swarm join recovery refused: {msg}");
            let _ = remove_if_matches(state, my_secret, my_seq);
            return Ok(None);
        }
        Err(err) => {
            eprintln!("cterm-net: swarm join recovery pull failed (preserving state): {err}");
            return Ok(None);
        }
    };

    if verified.is_member(&remote) && verified.admission_signers.get(&remote) == Some(&self_id) {
        let still_ours = state.with_lock(PAIRING_LOCK, || {
            if let Some(mut offer) = PairingFile::read(state)?
                && matches_offer(&offer, my_secret, my_seq)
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

    if verified.epoch < sub.epoch {
        let still_committing = state.with_lock(PAIRING_LOCK, || {
            Ok(matches!(
                PairingFile::read(state)?,
                Some(offer)
                    if matches_offer(&offer, my_secret, my_seq)
                        && offer.expires > now()
                        && matches!(offer.state, OfferState::Committing { remote: r, .. } if r == remote)
            ))
        })?;
        if !still_committing {
            return Ok(None);
        }
        // Leave pairing-outcome.json for reconcile_offer if 410 Gone occurs on this retry.
        return commit_and_mark(state, my_secret, my_seq, remote, label, serves, false).await;
    }

    // verified.epoch >= sub.epoch && !verified.is_member(&remote): the slot passed without
    // admitting `remote`. Clear both pairing-outcome.json and matching pairing.json.
    state.with_lock(PAIRING_LOCK, || {
        if Submission::read(state)?.as_ref() == Some(&sub) {
            remove_file(state, OUTCOME_FILE)?;
        }
        if let Some(offer) = PairingFile::read(state)?
            && matches_offer(&offer, my_secret, my_seq)
        {
            remove_file(state, PAIRING_FILE)?;
        }
        Ok(())
    })?;
    Ok(None)
}

async fn commit_and_mark(
    state: &StateDir,
    my_secret: &str,
    my_seq: u64,
    remote: EndpointId,
    label: &str,
    serves: bool,
    clear_outcome_on_offer_gone: bool,
) -> Result<Option<u64>> {
    let key = state.node_key()?;
    let client = ControlClient::from_state(state)?;
    let secret_hash = secret_hash_hex(my_secret);
    let rec = MemberRecord {
        id: remote,
        label: sanitize_label(label),
        role: Role::Admin,
        serves,
        color: None,
    };
    let mut submitted_epoch: Option<u64> = None;
    let committed = match client
        .commit_join_admission(
            state,
            IO_TIMEOUT,
            &secret_hash,
            remote,
            |cur| propose_add_member(cur, &key, rec.clone()),
            |cur| {
                state.with_lock(PAIRING_LOCK, || {
                    if !matches!(
                        PairingFile::read(state)?,
                        Some(offer)
                            if matches_offer(&offer, my_secret, my_seq)
                                && offer.expires > now()
                                && matches!(offer.state, OfferState::Committing { remote: r, .. } if r == remote)
                    ) {
                        bail!("pairing offer was cancelled before commit submission");
                    }
                    let epoch = cur.epoch + 1;
                    submitted_epoch = Some(epoch);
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
                })
            },
        )
        .await
    {
        Ok(v) => v,
        Err(ControlError::OfferGone) => {
            // Relay rejected the fenced commit before modifying swarm.log.
            state.with_lock(PAIRING_LOCK, || {
                if clear_outcome_on_offer_gone
                    && let Some(ep) = submitted_epoch
                    && Submission::read(state)?
                        .is_some_and(|s| s.remote == remote && s.epoch == ep)
                {
                    remove_file(state, OUTCOME_FILE)?;
                }
                if let Some(offer) = PairingFile::read(state)?
                    && matches_offer(&offer, my_secret, my_seq)
                {
                    remove_file(state, PAIRING_FILE)?;
                }
                Ok(())
            })?;
            return Ok(None);
        }
        Err(ControlError::Revoked(msg)) => {
            eprintln!("cterm-net: swarm join commit refused: {msg}");
            let _ = remove_if_matches(state, my_secret, my_seq);
            return Ok(None);
        }
        Err(err) => {
            // Ambiguous transport/timeout error: the relay may have durably committed the entry
            // before dropping the response. Preserve `Committing` state in `pairing.json`.
            eprintln!(
                "cterm-net: swarm join commit outcome ambiguous (preserving recovery state): {err}"
            );
            return Ok(None);
        }
    };
    let still_ours = state.with_lock(PAIRING_LOCK, || {
        if let Some(mut offer) = PairingFile::read(state)?
            && matches_offer(&offer, my_secret, my_seq)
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

async fn try_recover_admitted_log(
    client: &ControlClient,
    deadline: tokio::time::Instant,
) -> Result<Option<VerifiedSwarm>> {
    let recovery_deadline = deadline.min(tokio::time::Instant::now() + IO_TIMEOUT);
    loop {
        let rem = recovery_deadline
            .saturating_duration_since(tokio::time::Instant::now())
            .max(Duration::from_millis(1));
        match client.fetch_full_log(rem).await {
            Ok(verified) => return Ok(Some(verified)),
            Err(ControlError::Revoked(_)) => return Ok(None),
            Err(ControlError::Transport(err)) => {
                if tokio::time::Instant::now() >= recovery_deadline {
                    return Err(err);
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            Err(err) => return Err(err.into()),
        }
    }
}

/// Device side: submits the join request to the relay's pinned TLS 1.3 control plane, waits for
/// inviter admission, fetches and verifies the committed `swarm.log`, and installs swarm state.
pub async fn join(
    state: Arc<StateDir>,
    code: &PairingCode,
    label: &str,
    serves: bool,
    expect_id: Option<EndpointId>,
) -> Result<Option<VerifiedSwarm>> {
    join_with_approval_wait(
        state,
        code,
        label,
        serves,
        expect_id,
        APPROVAL_WAIT_TIMEOUT,
        WAIT_CUTOFF_SLACK,
    )
    .await
}

#[doc(hidden)]
pub async fn join_with_approval_wait(
    state: Arc<StateDir>,
    code: &PairingCode,
    label: &str,
    serves: bool,
    expect_id: Option<EndpointId>,
    approval_wait: Duration,
    wait_cutoff_slack: Duration,
) -> Result<Option<VerifiedSwarm>> {
    if state.path("swarm.log").exists() {
        bail!("this machine is already in a swarm");
    }
    if let Some(expected) = expect_id
        && code.id != expected
    {
        bail!("pairing code host id {} does not match expected inviter {}", code.id, expected);
    }
    let relay_url: iroh::RelayUrl = code.relay.parse().context("bad relay url in pairing code")?;
    let self_key = state.node_key()?;
    let self_id = self_key.public();
    let client = ControlClient::new(&relay_url, &code.relay_ca, self_key)?;
    let clean_label = sanitize_label(label);

    let mut recovered: Option<VerifiedSwarm> = None;
    let mut need_wait = false;

    // 1. Submit phase (idempotent for the same joiner EndpointId; shorter per-attempt timeout so
    //    a silent response drop retries within IO_TIMEOUT).
    let submit_deadline = tokio::time::Instant::now() + IO_TIMEOUT;
    loop {
        let rem = submit_deadline
            .saturating_duration_since(tokio::time::Instant::now())
            .min(SUBMIT_ATTEMPT_TIMEOUT)
            .max(Duration::from_millis(1));
        match client
            .submit_join_request(code.id, &code.secret, &clean_label, serves, rem)
            .await
        {
            Ok(JoinSubmitStatus::Pending) => {
                need_wait = true;
                break;
            }
            Ok(JoinSubmitStatus::Admitted) => break,
            Ok(JoinSubmitStatus::Busy) => return Ok(None),
            Ok(JoinSubmitStatus::Denied) => {
                let recovery_deadline = tokio::time::Instant::now() + IO_TIMEOUT;
                match try_recover_admitted_log(&client, recovery_deadline).await? {
                    Some(v) => {
                        recovered = Some(v);
                        break;
                    }
                    None => return Ok(None),
                }
            }
            Err(ControlError::Transport(err)) => {
                if tokio::time::Instant::now() >= submit_deadline {
                    let recovery_deadline = tokio::time::Instant::now() + IO_TIMEOUT;
                    if let Ok(Some(v)) = try_recover_admitted_log(&client, recovery_deadline).await
                    {
                        recovered = Some(v);
                        break;
                    }
                    return Err(err);
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            Err(err) => return Err(err.into()),
        }
    }

    // Start the approval-wait clock AFTER submit succeeded (plus slack) so the relay's
    // `PENDING_APPROVAL_TTL` cutoff has definitely elapsed before a final `403` is treated as
    // permanent non-membership; reserve a full IO_TIMEOUT afterwards for fetch/recovery.
    let wait_deadline = tokio::time::Instant::now() + approval_wait + wait_cutoff_slack;
    let fetch_deadline = wait_deadline + IO_TIMEOUT;

    // 2. Wait phase (bounded by wait_deadline so fetch_deadline retains a full IO_TIMEOUT).
    if need_wait {
        let mut admitted = false;
        while tokio::time::Instant::now() < wait_deadline {
            let rem = wait_deadline
                .saturating_duration_since(tokio::time::Instant::now())
                .min(Duration::from_secs(25))
                .max(Duration::from_millis(1));
            match client.wait_join_request(code.id, &code.secret, rem).await {
                Ok(JoinWaitStatus::Pending) => {}
                Ok(JoinWaitStatus::Admitted) => {
                    admitted = true;
                    break;
                }
                Ok(JoinWaitStatus::Denied) => {
                    match try_recover_admitted_log(&client, fetch_deadline).await? {
                        Some(v) => {
                            recovered = Some(v);
                            break;
                        }
                        None => return Ok(None),
                    }
                }
                Err(ControlError::Transport(_)) => {
                    if tokio::time::Instant::now() >= wait_deadline {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
                Err(err) => return Err(err.into()),
            }
        }
        if !admitted && recovered.is_none() {
            match try_recover_admitted_log(&client, fetch_deadline).await? {
                Some(v) => recovered = Some(v),
                None => return Ok(None),
            }
        }
    }

    // 3. Fetch phase (skipped if recovery already returned VerifiedSwarm).
    let verified = match recovered {
        Some(v) => v,
        None => loop {
            let rem = fetch_deadline
                .saturating_duration_since(tokio::time::Instant::now())
                .min(IO_TIMEOUT)
                .max(Duration::from_millis(1));
            match client.fetch_full_log(rem).await {
                Ok(v) => break v,
                Err(ControlError::Revoked(_)) => return Ok(None),
                Err(ControlError::Transport(err)) => {
                    if tokio::time::Instant::now() >= fetch_deadline {
                        return Err(err);
                    }
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
                Err(err) => return Err(err.into()),
            }
        },
    };

    // 4. Verify & install (single fetch, never double-fetching).
    if verified.admission_signers.get(&self_id) != Some(&code.id) {
        bail!("returned swarm.log was not signed by the inviting host");
    }
    let Some(me) = verified.members.get(&self_id) else {
        bail!("this device is not an active member of the returned swarm.log");
    };
    if me.role != Role::Admin || me.serves != serves {
        bail!(
            "inviter returned mismatched admission attributes (expected role=admin serves={serves}, got role={:?} serves={})",
            me.role,
            me.serves
        );
    }
    let log_bytes = serialize_log(&verified.entries)?;
    let installed = install_verified_log_expecting(&state, &log_bytes, Some(self_id))?;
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
            relay: "https://203.0.113.10:40000/".into(),
            relay_ca: vec![0x30, 0x82, 0x01, 0x0a],
        };
        let encoded = code.encode();
        assert!(encoded.contains("v=2"));
        assert!(encoded.contains("&r="));
        assert!(encoded.contains("&ca="));
        assert!(!encoded.contains("addr="));
        assert_eq!(PairingCode::decode(&encoded).unwrap(), code);
        assert!(PairingCode::decode("cterm://pair?v=1&id=abc&s=00").is_err());

        // Missing r or ca must be rejected.
        let id = code.id;
        assert!(PairingCode::decode(&format!("cterm://pair?v=2&id={id}&name=n&s=00ff&ca=AA")).is_err());
        assert!(PairingCode::decode(&format!("cterm://pair?v=2&id={id}&name=n&s=00ff&r=https://1.2.3.4:40000")).is_err());

        // Duplicate id, v, s, name, r, or ca parameters must be rejected.
        let id2 = iroh::SecretKey::generate().public();
        assert!(PairingCode::decode(&format!("{encoded}&id={id2}")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&v=2")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&s=1122")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&name=other")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&r=https://1.2.3.4:40000")).is_err());
        assert!(PairingCode::decode(&format!("{encoded}&ca=AA")).is_err());
    }

    #[cfg(feature = "relay")]
    #[tokio::test(flavor = "multi_thread")]
    async fn delayed_submit_approves_before_relay_cutoff() {
        // Regression test: if submit takes ~350ms, the old client clock (started before submit
        // with approval_wait=500ms) would time out at t=500ms while the relay's pending window
        // runs until t=350ms+500ms=850ms. Starting wait_deadline after submit succeeds keeps
        // joiner waiting through an approval at t=600ms.
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip: std::net::IpAddr = "127.0.0.1".parse().unwrap();
        let ca = crate::relay::root(&relay_dir, ip).unwrap();

        let host = Arc::new(StateDir::open(dir.path().join("host")).unwrap());
        let joiner = Arc::new(StateDir::open(dir.path().join("joiner")).unwrap());
        let host_key = host.node_key().unwrap();
        let joiner_id = joiner.node_key().unwrap().public();

        let ctrl_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let control_port = ctrl_listener.local_addr().unwrap().port();
        drop(ctrl_listener);
        let relay_url: iroh::RelayUrl =
            format!("https://127.0.0.1:{}", control_port - 1).parse().unwrap();
        let real_ctrl_addr = std::net::SocketAddr::from(([127, 0, 0, 1], control_port));

        let genesis = swarm::create_genesis(
            &host_key,
            "host",
            true,
            swarm::RelayInfo::from_der(relay_url.clone(), &ca),
            vec![],
        )
        .unwrap();
        let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
        swarm::install_verified_log(&host, &gbytes).unwrap();
        crate::relay::init_swarm(&relay_dir, &gbytes).unwrap();

        let pending_ttl = Duration::from_millis(500);
        let store = Arc::new(
            crate::control::server::RelaySwarmStore::open(&relay_dir)
                .unwrap()
                .with_pending_approval_ttl(pending_ttl),
        );
        let tls = crate::relay::server_tls_config(&relay_dir, ip).unwrap();
        let (_addr, _shutdown, _task) =
            crate::control::server::spawn_control_server(real_ctrl_addr, tls, store)
                .await
                .unwrap();

        // Proxy that delays connection #1 (/v1/join/challenge) by 350ms to simulate a slow submit.
        let proxy_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_ctrl_port = proxy_listener.local_addr().unwrap().port();
        let proxy_url: iroh::RelayUrl =
            format!("https://127.0.0.1:{}", proxy_ctrl_port - 1).parse().unwrap();
        let proxy_task = tokio::spawn(async move {
            let mut first = true;
            loop {
                let Ok((mut client_sock, _)) = proxy_listener.accept().await else {
                    return;
                };
                let delay = if first {
                    first = false;
                    Duration::from_millis(350)
                } else {
                    Duration::ZERO
                };
                tokio::spawn(async move {
                    if !delay.is_zero() {
                        tokio::time::sleep(delay).await;
                    }
                    let Ok(mut server_sock) = tokio::net::TcpStream::connect(real_ctrl_addr).await
                    else {
                        return;
                    };
                    let _ =
                        tokio::io::copy_bidirectional(&mut client_sock, &mut server_sock).await;
                });
            }
        });

        let mut code = offer(&host, "host", OFFER_TTL).await.unwrap();
        code.relay = proxy_url.to_string();

        let pending_notify = Arc::new(tokio::sync::Notify::new());
        let pending_cb = pending_notify.clone();
        let h_wait = host.clone();
        let s_wait = code.secret.clone();
        let wait_task = tokio::spawn(async move {
            wait_offer(&h_wait, &s_wait, move |_, _, _| {
                pending_cb.notify_one();
            })
            .await
            .unwrap()
        });

        let join_task = tokio::spawn({
            let joiner = joiner.clone();
            let code = code.clone();
            async move {
                join_with_approval_wait(
                    joiner,
                    &code,
                    "joiner",
                    false,
                    Some(code.id),
                    pending_ttl,
                    Duration::ZERO,
                )
                .await
            }
        });

        // Wait for submit to arrive (~350ms), then wait another 250ms (t=600ms > old client cutoff
        // 500ms, < relay cutoff 850ms) and approve.
        tokio::time::timeout(Duration::from_secs(5), pending_notify.notified())
            .await
            .expect("joiner should reach pending");
        tokio::time::sleep(Duration::from_millis(250)).await;
        decide_offer(&host, &code.secret, joiner_id, true).unwrap();

        let installed = join_task
            .await
            .unwrap()
            .unwrap()
            .expect("joiner must still accept approval before relay cutoff after delayed submit");
        assert_eq!(installed.epoch, 2);
        assert_eq!(wait_task.await.unwrap(), Some((joiner_id, "joiner".to_string())));
        proxy_task.abort();
    }
}
