//! Swarm membership log (`swarm.log`): single linear, append-only, hash-chained history signed by
//! per-Mac Ed25519 admin keys.

use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::{BASE64URL_NOPAD, HEXLOWER};
use iroh::{EndpointId, RelayUrl, SecretKey, Signature};
use serde::{Deserialize, Serialize};

use crate::{
    control::{ControlClient, ControlError},
    pair,
    state::{StateDir, read_private, sanitize_label, write_private},
};

pub const ENTRY_VERSION: u8 = 1;
pub const SERVER_COLOR_COUNT: u8 = 16;
pub const MAX_ENTRY_BYTES: usize = 256 * 1024;
const ENTRY_SIGN_DOMAIN: &[u8] = b"cterm-swarm-entry-v1\0";
const LEGACY_STATE: &[&str] = &[
    "authorized_devices",
    "swarm.enabled",
    "hosts.json",
    "migration-state.json",
    "migration-genesis.log",
    "migration-plan.json",
    "pending-linux.json",
    "pairing",
    "pairing.done",
    "pairing.pending",
    "pairing.decision",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    Admin,
    Member,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RelayInfo {
    pub url: RelayUrl,
    pub ca_der_b64: String,
}

impl RelayInfo {
    pub fn from_der(url: RelayUrl, ca_der: &[u8]) -> Self {
        Self { url, ca_der_b64: BASE64URL_NOPAD.encode(ca_der) }
    }

    pub fn ca_der(&self) -> Result<Vec<u8>> {
        let bytes = BASE64URL_NOPAD
            .decode(self.ca_der_b64.as_bytes())
            .context("invalid relay ca_der_b64")?;
        if bytes.is_empty() {
            bail!("relay ca_der_b64 is empty");
        }
        Ok(bytes)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MemberRecord {
    pub id: EndpointId,
    pub label: String,
    pub role: Role,
    pub serves: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EntryPayload {
    pub version: u8,
    pub swarm_id: EndpointId,
    pub epoch: u64,
    pub prev_hash: String,
    pub signer: EndpointId,
    pub relay: RelayInfo,
    pub members: Vec<MemberRecord>,
    pub revoked: Vec<EndpointId>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SignedEntry {
    pub payload_b64: String,
    pub signature_b64: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedSwarm {
    pub swarm_id: EndpointId,
    pub epoch: u64,
    pub tip_hash: [u8; 32],
    pub relay: RelayInfo,
    pub members: BTreeMap<EndpointId, MemberRecord>,
    pub revoked: BTreeSet<EndpointId>,
    pub entries: Vec<SignedEntry>,
    pub admission_signers: HashMap<EndpointId, EndpointId>,
}

impl VerifiedSwarm {
    pub fn tip_hash_hex(&self) -> String {
        HEXLOWER.encode(&self.tip_hash)
    }

    pub fn is_member(&self, id: &EndpointId) -> bool {
        self.members.contains_key(id)
    }

    pub fn is_admin(&self, id: &EndpointId) -> bool {
        self.members.get(id).is_some_and(|m| m.role == Role::Admin)
    }
}

fn sign_message(payload_bytes: &[u8]) -> Vec<u8> {
    let mut msg = Vec::with_capacity(ENTRY_SIGN_DOMAIN.len() + payload_bytes.len());
    msg.extend_from_slice(ENTRY_SIGN_DOMAIN);
    msg.extend_from_slice(payload_bytes);
    msg
}

/// Signs `payload` with `key`, enforcing `MAX_ENTRY_BYTES`.
pub fn sign_entry(payload: &EntryPayload, key: &SecretKey) -> Result<SignedEntry> {
    if payload.signer != key.public() {
        bail!("payload signer {} does not match key {}", payload.signer, key.public());
    }
    let payload_bytes = serde_json::to_vec(payload).context("serializing entry payload")?;
    let sig = key.sign(&sign_message(&payload_bytes));
    let entry = SignedEntry {
        payload_b64: BASE64URL_NOPAD.encode(&payload_bytes),
        signature_b64: BASE64URL_NOPAD.encode(&sig.to_bytes()),
    };
    let encoded_len = serde_json::to_vec(&entry).context("measuring signed entry")?.len();
    if encoded_len > MAX_ENTRY_BYTES {
        bail!("signed entry exceeds MAX_ENTRY_BYTES ({encoded_len} > {MAX_ENTRY_BYTES})");
    }
    Ok(entry)
}

fn decode_and_verify_sig(entry: &SignedEntry) -> Result<(Vec<u8>, EntryPayload)> {
    let encoded_len = serde_json::to_vec(entry).context("measuring signed entry")?.len();
    if encoded_len > MAX_ENTRY_BYTES {
        bail!("signed entry exceeds MAX_ENTRY_BYTES ({encoded_len} > {MAX_ENTRY_BYTES})");
    }
    let payload_bytes = BASE64URL_NOPAD
        .decode(entry.payload_b64.as_bytes())
        .context("decoding payload_b64")?;
    if payload_bytes.len() > MAX_ENTRY_BYTES {
        bail!("entry payload exceeds MAX_ENTRY_BYTES");
    }
    let sig_bytes = BASE64URL_NOPAD
        .decode(entry.signature_b64.as_bytes())
        .context("decoding signature_b64")?;
    let sig_arr: [u8; 64] = sig_bytes
        .as_slice()
        .try_into()
        .map_err(|_| anyhow!("signature must be 64 bytes"))?;
    let sig = Signature::from_bytes(&sig_arr);
    let payload: EntryPayload =
        serde_json::from_slice(&payload_bytes).context("parsing entry payload JSON")?;
    if payload.version != ENTRY_VERSION {
        bail!("unsupported entry version {}", payload.version);
    }
    payload
        .signer
        .verify(&sign_message(&payload_bytes), &sig)
        .context("invalid Ed25519 signature on swarm entry")?;
    Ok((payload_bytes, payload))
}

fn validate_member_sets(
    payload: &EntryPayload,
) -> Result<(BTreeMap<EndpointId, MemberRecord>, BTreeSet<EndpointId>)> {
    let mut members = BTreeMap::new();
    for m in &payload.members {
        if members.insert(m.id, m.clone()).is_some() {
            bail!("duplicate member {} at epoch {}", m.id, payload.epoch);
        }
    }
    let mut revoked = BTreeSet::new();
    for id in &payload.revoked {
        if !revoked.insert(*id) {
            bail!("duplicate revoked id {id} at epoch {}", payload.epoch);
        }
        if members.contains_key(id) {
            bail!("id {id} is both active and revoked at epoch {}", payload.epoch);
        }
    }
    if !members.values().any(|m| m.role == Role::Admin) {
        bail!("swarm at epoch {} must have at least one active admin", payload.epoch);
    }
    Ok((members, revoked))
}

fn verify_genesis(entry: &SignedEntry) -> Result<VerifiedSwarm> {
    let (payload_bytes, payload) = decode_and_verify_sig(entry)?;
    if payload.epoch != 1 {
        bail!("genesis entry must have epoch 1, got {}", payload.epoch);
    }
    if !payload.prev_hash.is_empty() {
        bail!("genesis entry must have empty prev_hash");
    }
    if payload.signer != payload.swarm_id {
        bail!("genesis signer {} must equal swarm_id {}", payload.signer, payload.swarm_id);
    }
    let _ = payload.relay.ca_der()?;
    let (members, revoked) = validate_member_sets(&payload)?;
    match members.get(&payload.signer) {
        Some(m) if m.role == Role::Admin => {}
        _ => bail!("genesis signer must be an active admin"),
    }
    let tip_hash = *blake3::hash(&payload_bytes).as_bytes();
    let mut admission_signers = HashMap::new();
    for id in members.keys() {
        admission_signers.insert(*id, payload.signer);
    }
    Ok(VerifiedSwarm {
        swarm_id: payload.swarm_id,
        epoch: 1,
        tip_hash,
        relay: payload.relay,
        members,
        revoked,
        entries: vec![entry.clone()],
        admission_signers,
    })
}

impl VerifiedSwarm {
    /// Validates and applies `next` in place without cloning the existing entry prefix (O(1) per entry).
    pub fn apply_next_entry_in_place(&mut self, next: SignedEntry) -> Result<()> {
        let (payload_bytes, payload) = decode_and_verify_sig(&next)?;
        if payload.swarm_id != self.swarm_id {
            bail!("swarm_id mismatch: expected {}, got {}", self.swarm_id, payload.swarm_id);
        }
        let expected_epoch = self.epoch.checked_add(1).ok_or_else(|| anyhow!("epoch overflow"))?;
        if payload.epoch != expected_epoch {
            bail!("epoch mismatch: expected {expected_epoch}, got {}", payload.epoch);
        }
        let expected_prev_hash = self.tip_hash_hex();
        if payload.prev_hash != expected_prev_hash {
            bail!("prev_hash mismatch at epoch {}", payload.epoch);
        }
        if payload.relay != self.relay {
            bail!("relay config is immutable after genesis (epoch {})", payload.epoch);
        }
        match self.members.get(&payload.signer) {
            Some(m) if m.role == Role::Admin => {}
            _ => bail!("signer {} is not an active admin in epoch {}", payload.signer, self.epoch),
        }
        let (members, revoked) = validate_member_sets(&payload)?;

        for id in &self.revoked {
            if !revoked.contains(id) {
                bail!("revoked id {id} cannot be un-revoked at epoch {}", payload.epoch);
            }
        }
        for (id, prev_m) in &self.members {
            match members.get(id) {
                None => {
                    if !revoked.contains(id) {
                        bail!("removed member {id} must be added to revoked at epoch {}", payload.epoch);
                    }
                }
                Some(new_m) => {
                    if new_m.role != prev_m.role {
                        bail!("member {id} role is immutable at epoch {}", payload.epoch);
                    }
                }
            }
        }

        for id in members.keys() {
            if !self.members.contains_key(id) {
                self.admission_signers.insert(*id, payload.signer);
            }
        }
        self.epoch = payload.epoch;
        self.tip_hash = *blake3::hash(&payload_bytes).as_bytes();
        self.members = members;
        self.revoked = revoked;
        self.entries.push(next);
        Ok(())
    }
}

/// Validates a single transition from `prev` to `next`.
pub fn verify_next_entry(prev: &VerifiedSwarm, next: &SignedEntry) -> Result<VerifiedSwarm> {
    let mut cloned = prev.clone();
    cloned.apply_next_entry_in_place(next.clone())?;
    Ok(cloned)
}

/// Parses and verifies a complete NDJSON `swarm.log` in O(N) time without prefix cloning.
pub fn verify_log(bytes: &[u8], pinned_swarm_id: Option<EndpointId>) -> Result<VerifiedSwarm> {
    let text = std::str::from_utf8(bytes).context("swarm.log is not valid UTF-8")?;
    let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
    let first_line = lines.next().ok_or_else(|| anyhow!("swarm.log is empty"))?;
    if first_line.len() > MAX_ENTRY_BYTES {
        bail!("genesis line exceeds MAX_ENTRY_BYTES");
    }
    let first: SignedEntry = serde_json::from_str(first_line).context("parsing genesis entry")?;
    let mut state = verify_genesis(&first)?;
    if let Some(pin) = pinned_swarm_id
        && state.swarm_id != pin
    {
        bail!("swarm_id {} does not match pinned swarm_id {pin}", state.swarm_id);
    }
    for line in lines {
        if line.len() > MAX_ENTRY_BYTES {
            bail!("swarm.log entry exceeds MAX_ENTRY_BYTES");
        }
        let next: SignedEntry = serde_json::from_str(line).context("parsing swarm.log entry")?;
        state.apply_next_entry_in_place(next)?;
    }
    Ok(state)
}

pub fn serialize_log(entries: &[SignedEntry]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    for entry in entries {
        serde_json::to_writer(&mut out, entry).context("serializing signed entry")?;
        out.push(b'\n');
    }
    Ok(out)
}

/// Creates a verified epoch-1 genesis swarm log signed by `key`.
pub fn create_genesis(
    key: &SecretKey,
    label: &str,
    serves: bool,
    relay: RelayInfo,
    extra_members: Vec<MemberRecord>,
) -> Result<VerifiedSwarm> {
    let self_id = key.public();
    let mut seen = HashSet::new();
    seen.insert(self_id);
    let mut members = vec![MemberRecord {
        id: self_id,
        label: sanitize_label(label),
        role: Role::Admin,
        serves,
        color: None,
    }];
    for mut m in extra_members {
        if !seen.insert(m.id) {
            bail!("duplicate member {} in genesis", m.id);
        }
        m.label = sanitize_label(&m.label);
        members.push(m);
    }
    let payload = EntryPayload {
        version: ENTRY_VERSION,
        swarm_id: self_id,
        epoch: 1,
        prev_hash: String::new(),
        signer: self_id,
        relay,
        members,
        revoked: Vec::new(),
    };
    let signed = sign_entry(&payload, key)?;
    verify_genesis(&signed)
}

fn propose_entry(
    current: &VerifiedSwarm,
    key: &SecretKey,
    members: impl IntoIterator<Item = MemberRecord>,
    revoked: impl IntoIterator<Item = EndpointId>,
) -> Result<SignedEntry> {
    let payload = EntryPayload {
        version: ENTRY_VERSION,
        swarm_id: current.swarm_id,
        epoch: current.epoch + 1,
        prev_hash: current.tip_hash_hex(),
        signer: key.public(),
        relay: current.relay.clone(),
        members: members.into_iter().collect(),
        revoked: revoked.into_iter().collect(),
    };
    let entry = sign_entry(&payload, key)?;
    verify_next_entry(current, &entry)?;
    Ok(entry)
}

/// Claims the next epoch without changing membership, fencing out an older pending proposal.
pub(crate) fn propose_barrier(current: &VerifiedSwarm, key: &SecretKey) -> Result<SignedEntry> {
    propose_entry(current, key, current.members.values().cloned(), current.revoked.iter().copied())
}

/// Proposes adding `member` (or updating its label/serves if already active with the same role).
/// Returns `Ok(None)` if `member` is already active with identical role, label, and serves.
pub fn propose_add_member(
    current: &VerifiedSwarm,
    key: &SecretKey,
    mut member: MemberRecord,
) -> Result<Option<SignedEntry>> {
    let signer = key.public();
    if !current.is_admin(&signer) {
        bail!("signer {signer} is not an active admin");
    }
    if current.revoked.contains(&member.id) {
        bail!("node {} is permanently revoked and cannot be re-admitted", member.id);
    }
    member.label = sanitize_label(&member.label);
    let mut members = current.members.clone();
    if let Some(existing) = members.get(&member.id) {
        if existing.role != member.role {
            bail!("cannot change role of existing member {}", member.id);
        }
        if member.color.is_none() {
            member.color = existing.color;
        }
        if existing.label == member.label
            && existing.serves == member.serves
            && existing.color == member.color
        {
            return Ok(None);
        }
    }
    members.insert(member.id, member);
    propose_entry(current, key, members.into_values(), current.revoked.iter().copied()).map(Some)
}

/// Proposes kicking `target`, permanently adding it to `revoked`.
/// Returns `Ok(None)` if `target` is already revoked and not a member.
pub fn propose_kick(
    current: &VerifiedSwarm,
    key: &SecretKey,
    target: EndpointId,
) -> Result<Option<SignedEntry>> {
    let signer = key.public();
    if !current.is_admin(&signer) {
        bail!("signer {signer} is not an active admin");
    }
    if !current.members.contains_key(&target) {
        if current.revoked.contains(&target) {
            return Ok(None);
        }
        bail!("node {target} is not a member of the swarm");
    }
    let mut members = current.members.clone();
    members.remove(&target);
    if !members.values().any(|m| m.role == Role::Admin) {
        bail!("cannot kick the last remaining admin");
    }
    let mut revoked = current.revoked.clone();
    revoked.insert(target);
    propose_entry(current, key, members.into_values(), revoked).map(Some)
}

/// Proposes updating `serves` for `target`. Returns `Ok(None)` if unchanged.
pub fn propose_set_serves(
    current: &VerifiedSwarm,
    key: &SecretKey,
    target: EndpointId,
    serves: bool,
) -> Result<Option<SignedEntry>> {
    let signer = key.public();
    if !current.is_admin(&signer) {
        bail!("signer {signer} is not an active admin");
    }
    let mut members = current.members.clone();
    let rec = members
        .get_mut(&target)
        .ok_or_else(|| anyhow!("node {target} is not a member of the swarm"))?;
    if rec.serves == serves {
        return Ok(None);
    }
    rec.serves = serves;
    propose_entry(current, key, members.into_values(), current.revoked.iter().copied()).map(Some)
}

/// Proposes updating `color` (`Some(0..16)` or `None` for auto) for `target`. Returns `Ok(None)` if unchanged.
pub fn propose_set_color(
    current: &VerifiedSwarm,
    key: &SecretKey,
    target: EndpointId,
    color: Option<u8>,
) -> Result<Option<SignedEntry>> {
    let signer = key.public();
    if !current.is_admin(&signer) {
        bail!("signer {signer} is not an active admin");
    }
    if let Some(c) = color
        && c >= SERVER_COLOR_COUNT
    {
        bail!("color must be in 0..{SERVER_COLOR_COUNT} (got {c})");
    }
    let mut members = current.members.clone();
    let rec = members
        .get_mut(&target)
        .ok_or_else(|| anyhow!("node {target} is not a member of the swarm"))?;
    if rec.color == color {
        return Ok(None);
    }
    rec.color = color;
    propose_entry(current, key, members.into_values(), current.revoked.iter().copied()).map(Some)
}

/// Proposes updating `label` for `target`. Returns `Ok(None)` if unchanged.
pub fn propose_set_label(
    current: &VerifiedSwarm,
    key: &SecretKey,
    target: EndpointId,
    label: &str,
) -> Result<Option<SignedEntry>> {
    let signer = key.public();
    if !current.is_admin(&signer) {
        bail!("signer {signer} is not an active admin");
    }
    let clean: String = label.chars().filter(|c| !c.is_control()).take(64).collect();
    let clean = clean.trim();
    if clean.is_empty() {
        bail!("label must not be empty");
    }
    let mut members = current.members.clone();
    let rec = members
        .get_mut(&target)
        .ok_or_else(|| anyhow!("node {target} is not a member of the swarm"))?;
    if rec.label == clean {
        return Ok(None);
    }
    rec.label = clean.to_string();
    propose_entry(current, key, members.into_values(), current.revoked.iter().copied()).map(Some)
}

/// Loads and verifies this node's `swarm.log`. Returns `Ok(None)` if absent, `Err` if corrupt or
/// unreadable.
pub fn load_state_swarm(state: &StateDir) -> Result<Option<VerifiedSwarm>> {
    let Some(bytes) = read_private(&state.path("swarm.log"))? else {
        return Ok(None);
    };
    Ok(Some(verify_log(&bytes, None).context("verifying local swarm.log")?))
}

fn save_state_swarm_monotonic_unlocked(
    state: &StateDir,
    incoming: &VerifiedSwarm,
    allow_install: bool,
) -> Result<VerifiedSwarm> {
    let log_path = state.path("swarm.log");
    if let Some(existing_bytes) = read_private(&log_path)? {
        let existing = verify_log(&existing_bytes, None).context("verifying existing swarm.log")?;
        if existing.swarm_id != incoming.swarm_id {
            bail!(
                "refusing to overwrite swarm {} with different swarm {}",
                existing.swarm_id,
                incoming.swarm_id
            );
        }
        if incoming.epoch == existing.epoch {
            if incoming.tip_hash != existing.tip_hash {
                bail!("conflicting swarm.log tip at epoch {}", existing.epoch);
            }
            return Ok(existing);
        }
        if incoming.epoch < existing.epoch {
            if existing.entries.get(..incoming.entries.len()) != Some(incoming.entries.as_slice()) {
                bail!("incoming swarm.log is not a prefix of existing swarm.log");
            }
            return Ok(existing);
        }
        if incoming.entries.get(..existing.entries.len()) != Some(existing.entries.as_slice()) {
            bail!("incoming swarm.log does not strictly extend existing swarm.log");
        }
    } else if !allow_install {
        bail!("local swarm enrollment was removed; refusing to restore it");
    }
    let bytes = serialize_log(&incoming.entries)?;
    write_private(&log_path, &bytes)?;
    Ok(incoming.clone())
}

/// Updates an installed swarm monotonically under `swarm.lock` without re-enrolling it.
pub fn save_state_swarm_monotonic(
    state: &StateDir,
    incoming: &VerifiedSwarm,
) -> Result<VerifiedSwarm> {
    state.with_lock("swarm.lock", || save_state_swarm_monotonic_unlocked(state, incoming, false))
}

/// Verifies `log_bytes`, merges monotonically into `swarm.log`, ensures relay config is set, and
/// durably writes `swarm.enabled`.
pub fn install_verified_log(state: &StateDir, log_bytes: &[u8]) -> Result<VerifiedSwarm> {
    install_verified_log_expecting(state, log_bytes, None)
}

/// Like `install_verified_log`, optionally asserting that this machine's `node.key` equals
/// `expect_self` and that `expect_self` is an active member in `log_bytes` before writing anything.
pub fn install_verified_log_expecting(
    state: &StateDir,
    log_bytes: &[u8],
    expect_self: Option<EndpointId>,
) -> Result<VerifiedSwarm> {
    let incoming = verify_log(log_bytes, None).context("verifying incoming swarm.log")?;
    let ca_der = incoming.relay.ca_der()?;
    state.with_lock("swarm.lock", || {
        if let Some(expected) = expect_self {
            let actual = state.existing_node_key()?.context("local node.key is missing")?.public();
            if actual != expected {
                bail!("local node id {actual} does not match --expect-self {expected}");
            }
            if !incoming.is_member(&expected) {
                bail!("expected node id {expected} is not an active member of the incoming swarm.log");
            }
        }
        let merged = save_state_swarm_monotonic_unlocked(state, &incoming, true)?;
        state.set_relay(&merged.relay.url, &ca_der)?;
        for legacy in LEGACY_STATE {
            let _ = std::fs::remove_file(state.path(legacy));
        }
        Ok(merged)
    })
}

fn with_leave_locks<T>(state: &StateDir, f: impl FnOnce() -> Result<T>) -> Result<T> {
    state.with_lock("pairing.lock", || state.with_lock("swarm.lock", f))
}

fn forget_local_state(state: &StateDir, check: impl FnOnce() -> Result<()>) -> Result<()> {
    with_leave_locks(state, || {
        check()?;
        state.remove_files(LEGACY_STATE.iter().copied().chain([
            "pairing.json",
            "pairing-seq",
            "pairing-outcome.json",
            "addresses",
            "serve-addrs",
            "serve-ready",
            "relay",
            "relay-ca.der",
            "swarm.log",
            "node.key",
        ]))
    })
}

/// Leaves the swarm through its pinned relay before forgetting local state. An explicit
/// `forget_only` reset does not inspect or contact the relay and cannot revoke the old identity.
pub async fn leave(state: &StateDir, forget_only: bool) -> Result<()> {
    if forget_only {
        return forget_local_state(state, || Ok(()));
    }

    pair::cancel_offer(state).await?;
    let (key, local) = state.with_lock("swarm.lock", || {
        Ok((state.existing_node_key()?, load_state_swarm(state)?))
    })?;
    let self_id = key.as_ref().map(SecretKey::public);
    let swarm_id = local.as_ref().map(|v| v.swarm_id);
    let check_local = || {
        if read_private(&state.path("pairing-outcome.json"))?.is_some() {
            bail!("pairing admission already submitted; run offer-reconcile before leaving");
        }
        if state.existing_node_key()?.as_ref().map(SecretKey::public) != self_id
            || load_state_swarm(state)?.map(|v| v.swarm_id) != swarm_id
        {
            bail!("local swarm or node identity changed during leave; refusing to forget it");
        }
        Ok(())
    };

    if let Some(local) = local {
        let key = key.context("local node.key is missing; cannot confirm swarm revocation")?;
        let target = key.public();
        if !local.revoked.contains(&target) {
            let client = ControlClient::new(&local.relay.url, &local.relay.ca_der()?, key.clone())?;
            let timeout = Duration::from_secs(5);
            // The pinned relay checks active membership when issuing a challenge and when
            // authenticating the read. A 403 during this read is not a commit rejection.
            match client.pull(state, timeout).await {
                Ok(current) if current.revoked.contains(&target) => {}
                Ok(_) => {
                    let committed = client
                        .commit_with_rebase_guarded(
                            state,
                            timeout,
                            |cur| {
                                if cur.revoked.contains(&target) {
                                    return Ok(None);
                                }
                                propose_kick(cur, &key, target)
                            },
                            |_| with_leave_locks(state, check_local),
                        )
                        .await
                        .context("could not confirm self-revocation at the relay")?;
                    if !committed.revoked.contains(&target) {
                        bail!("relay commit did not revoke this node");
                    }
                }
                Err(ControlError::Revoked(_)) if local.is_member(&target) => {}
                Err(err) => return Err(err).context("could not confirm membership at the relay"),
            }
        }
    }
    forget_local_state(state, check_local)
}

/// Canonical JSON projection for `cterm-net swarm status` and `cterm-net swarm watch`.
pub fn status_json(
    state: &StateDir,
    verified: &VerifiedSwarm,
    stale: bool,
) -> Result<serde_json::Value> {
    status_json_with_relay_version(state, verified, stale, None)
}

/// Canonical JSON projection for `cterm-net swarm status`, optionally including the live relay
/// build version (`""` when a reachable relay predates `relay_version` reporting).
pub fn status_json_with_relay_version(
    state: &StateDir,
    verified: &VerifiedSwarm,
    stale: bool,
    relay_version: Option<&str>,
) -> Result<serde_json::Value> {
    let self_id = state.node_key()?.public();
    let addrs_map = state.addresses().unwrap_or_default();
    let self_member = verified.members.get(&self_id);
    let self_role = self_member.map(|m| m.role);
    let self_serves = self_member.map(|m| m.serves).unwrap_or(false);

    let mut members = Vec::with_capacity(verified.members.len());
    let mut servers = Vec::new();
    for m in verified.members.values() {
        let addrs: Vec<String> = addrs_map
            .get(&m.id)
            .map(|list| list.iter().map(ToString::to_string).collect())
            .unwrap_or_default();
        let mut member_json = serde_json::json!({
            "id": m.id.to_string(),
            "label": m.label,
            "role": m.role,
            "serves": m.serves,
            "addrs": addrs,
        });
        if let Some(c) = m.color
            && let Some(map) = member_json.as_object_mut()
        {
            map.insert("color".into(), serde_json::Value::from(c));
        }
        members.push(member_json);
        if m.serves && m.id != self_id {
            let mut server_json = serde_json::json!({
                "id": m.id.to_string(),
                "name": m.label,
                "addrs": addrs,
            });
            if let Some(c) = m.color
                && let Some(map) = server_json.as_object_mut()
            {
                map.insert("color".into(), serde_json::Value::from(c));
            }
            servers.push(server_json);
        }
    }

    let mut obj = serde_json::json!({
        "enabled": true,
        "stale": stale,
        "swarm_id": verified.swarm_id.to_string(),
        "epoch": verified.epoch,
        "self_id": self_id.to_string(),
        "self_role": self_role,
        "self_serves": self_serves,
        "members": members,
        "servers": servers,
    });
    if let Some(rv) = relay_version
        && let Some(map) = obj.as_object_mut()
    {
        map.insert("relay_version".into(), serde_json::Value::String(rv.to_string()));
    }
    Ok(obj)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_relay() -> RelayInfo {
        RelayInfo::from_der("https://127.0.0.1:40000".parse().unwrap(), &[1, 2, 3, 4])
    }

    #[test]
    fn genesis_add_kick_and_admission_signers() {
        let founder = SecretKey::generate();
        let mac2 = SecretKey::generate();
        let linux = SecretKey::generate();

        let s1 = create_genesis(
            &founder,
            "mac1",
            true,
            test_relay(),
            vec![MemberRecord {
                id: linux.public(),
                label: "box".into(),
                role: Role::Member,
                serves: true,
                color: None,
            }],
        )
        .unwrap();
        assert_eq!(s1.epoch, 1);
        assert_eq!(s1.admission_signers.get(&founder.public()), Some(&founder.public()));
        assert_eq!(s1.admission_signers.get(&linux.public()), Some(&founder.public()));

        let e2 = propose_add_member(
            &s1,
            &founder,
            MemberRecord {
                id: mac2.public(),
                label: "mac2".into(),
                role: Role::Admin,
                serves: false,
                color: None,
            },
        )
        .unwrap()
        .unwrap();
        let s2 = verify_next_entry(&s1, &e2).unwrap();
        assert_eq!(s2.epoch, 2);
        assert_eq!(s2.admission_signers.get(&mac2.public()), Some(&founder.public()));

        // Idempotent add returns None.
        assert!(
            propose_add_member(
                &s2,
                &mac2,
                MemberRecord {
                    id: mac2.public(),
                    label: "mac2".into(),
                    role: Role::Admin,
                    serves: false,
                    color: None,
                },
            )
            .unwrap()
            .is_none()
        );

        // mac2 kicks linux.
        let e3 = propose_kick(&s2, &mac2, linux.public()).unwrap().unwrap();
        let s3 = verify_next_entry(&s2, &e3).unwrap();
        assert!(!s3.is_member(&linux.public()));
        assert!(s3.revoked.contains(&linux.public()));

        // Re-admitting revoked key is rejected.
        assert!(
            propose_add_member(
                &s3,
                &founder,
                MemberRecord {
                    id: linux.public(),
                    label: "box".into(),
                    role: Role::Member,
                    serves: true,
                    color: None,
                },
            )
            .is_err()
        );

        // Full log round-trip.
        let bytes = serialize_log(&s3.entries).unwrap();
        let verified = verify_log(&bytes, Some(founder.public())).unwrap();
        assert_eq!(verified.epoch, 3);
        assert_eq!(verified.tip_hash, s3.tip_hash);
    }

    #[test]
    fn transition_invariants_reject_forgeries() {
        let founder = SecretKey::generate();
        let member = SecretKey::generate();
        let s1 = create_genesis(
            &founder,
            "mac1",
            true,
            test_relay(),
            vec![MemberRecord {
                id: member.public(),
                label: "linux".into(),
                role: Role::Member,
                serves: true,
                color: None,
            }],
        )
        .unwrap();

        // Non-admin signer rejected.
        let bad_signer_payload = EntryPayload {
            version: ENTRY_VERSION,
            swarm_id: s1.swarm_id,
            epoch: 2,
            prev_hash: s1.tip_hash_hex(),
            signer: member.public(),
            relay: s1.relay.clone(),
            members: s1.members.values().cloned().collect(),
            revoked: vec![],
        };
        let bad_signer = sign_entry(&bad_signer_payload, &member).unwrap();
        assert!(verify_next_entry(&s1, &bad_signer).is_err());

        // Bad prev_hash rejected.
        let bad_hash_payload = EntryPayload {
            version: ENTRY_VERSION,
            swarm_id: s1.swarm_id,
            epoch: 2,
            prev_hash: "00".repeat(32),
            signer: founder.public(),
            relay: s1.relay.clone(),
            members: s1.members.values().cloned().collect(),
            revoked: vec![],
        };
        let bad_hash = sign_entry(&bad_hash_payload, &founder).unwrap();
        assert!(verify_next_entry(&s1, &bad_hash).is_err());

        // Role mutation rejected.
        let mut promoted: Vec<MemberRecord> = s1.members.values().cloned().collect();
        promoted.iter_mut().find(|m| m.id == member.public()).unwrap().role = Role::Admin;
        let role_mut_payload = EntryPayload {
            version: ENTRY_VERSION,
            swarm_id: s1.swarm_id,
            epoch: 2,
            prev_hash: s1.tip_hash_hex(),
            signer: founder.public(),
            relay: s1.relay.clone(),
            members: promoted,
            revoked: vec![],
        };
        let role_mut = sign_entry(&role_mut_payload, &founder).unwrap();
        assert!(verify_next_entry(&s1, &role_mut).is_err());

        // Removing member without adding to revoked rejected.
        let silent_drop_payload = EntryPayload {
            version: ENTRY_VERSION,
            swarm_id: s1.swarm_id,
            epoch: 2,
            prev_hash: s1.tip_hash_hex(),
            signer: founder.public(),
            relay: s1.relay.clone(),
            members: vec![s1.members[&founder.public()].clone()],
            revoked: vec![],
        };
        let silent_drop = sign_entry(&silent_drop_payload, &founder).unwrap();
        assert!(verify_next_entry(&s1, &silent_drop).is_err());

        // Zero-admin lockout rejected.
        assert!(propose_kick(&s1, &founder, founder.public()).is_err());

        // Oversized entry rejected.
        let huge_payload = EntryPayload {
            version: ENTRY_VERSION,
            swarm_id: s1.swarm_id,
            epoch: 2,
            prev_hash: s1.tip_hash_hex(),
            signer: founder.public(),
            relay: s1.relay.clone(),
            members: vec![MemberRecord {
                id: founder.public(),
                label: "a".repeat(MAX_ENTRY_BYTES),
                role: Role::Admin,
                serves: true,
                color: None,
            }],
            revoked: vec![member.public()],
        };
        assert!(sign_entry(&huge_payload, &founder).is_err());
    }

    #[test]
    fn monotonic_persistence_and_fail_closed_loader() {
        let dir = tempfile::tempdir().unwrap();
        let state = StateDir::open(dir.path().join("remote")).unwrap();
        let founder = state.node_key().unwrap();
        let peer = SecretKey::generate();

        // Not enabled -> Ok(None).
        assert!(load_state_swarm(&state).unwrap().is_none());

        let s1 = create_genesis(&founder, "mac1", true, test_relay(), vec![]).unwrap();
        let e2 = propose_add_member(
            &s1,
            &founder,
            MemberRecord { id: peer.public(), label: "p".into(), role: Role::Admin, serves: true, color: None },
        )
        .unwrap()
        .unwrap();
        let s2 = verify_next_entry(&s1, &e2).unwrap();

        install_verified_log(&state, &serialize_log(&s2.entries).unwrap()).unwrap();
        // Saving older prefix s1 returns s2 without rolling back.
        let kept = save_state_swarm_monotonic(&state, &s1).unwrap();
        assert_eq!(kept.epoch, 2);

        // Saving a forked epoch 2 fails.
        let other = SecretKey::generate();
        let e2_fork = propose_add_member(
            &s1,
            &founder,
            MemberRecord { id: other.public(), label: "o".into(), role: Role::Admin, serves: true, color: None },
        )
        .unwrap()
        .unwrap();
        let s2_fork = verify_next_entry(&s1, &e2_fork).unwrap();
        assert!(save_state_swarm_monotonic(&state, &s2_fork).is_err());

        // Corrupt swarm.log fails closed.
        write_private(&state.path("swarm.log"), b"corrupt json\n").unwrap();
        assert!(load_state_swarm(&state).is_err());

        // Missing swarm.log returns Ok(None) (unenrolled).
        std::fs::remove_file(state.path("swarm.log")).unwrap();
        assert!(load_state_swarm(&state).unwrap().is_none());

        // install_verified_log cleans up stale legacy files.
        for legacy in [
            "authorized_devices",
            "swarm.enabled",
            "hosts.json",
            "migration-state.json",
            "migration-genesis.log",
            "migration-plan.json",
            "pending-linux.json",
            "pairing",
            "pairing.done",
            "pairing.pending",
            "pairing.decision",
        ] {
            write_private(&state.path(legacy), b"old\n").unwrap();
        }
        install_verified_log(&state, &serialize_log(&s1.entries).unwrap()).unwrap();
        for legacy in [
            "authorized_devices",
            "swarm.enabled",
            "hosts.json",
            "migration-state.json",
            "migration-genesis.log",
            "migration-plan.json",
            "pending-linux.json",
            "pairing",
            "pairing.done",
            "pairing.pending",
            "pairing.decision",
        ] {
            assert!(!state.path(legacy).exists(), "legacy file {legacy} should be removed");
        }
    }

    #[test]
    fn install_verified_log_expect_self_rejects_mismatch_without_writing() {
        let dir = tempfile::tempdir().unwrap();
        let state = StateDir::open(dir.path().join("remote")).unwrap();
        let founder = SecretKey::generate();
        let s1 = create_genesis(&founder, "mac1", true, test_relay(), vec![]).unwrap();
        let bytes = serialize_log(&s1.entries).unwrap();

        // Wrong expect_self fails without creating swarm.log.
        assert!(install_verified_log_expecting(&state, &bytes, Some(founder.public())).is_err());
        assert!(!state.path("swarm.log").exists());

        // Matching local key that is NOT in swarm.log also fails without writing.
        let local_id = state.node_key().unwrap().public();
        assert!(install_verified_log_expecting(&state, &bytes, Some(local_id)).is_err());
        assert!(!state.path("swarm.log").exists());
    }

    #[test]
    fn status_json_includes_relay_version_only_when_provided() {
        let dir = tempfile::tempdir().unwrap();
        let state = StateDir::open(dir.path().join("remote")).unwrap();
        let key = state.node_key().unwrap();
        let verified = create_genesis(&key, "mac1", true, test_relay(), vec![]).unwrap();

        let without = status_json(&state, &verified, false).unwrap();
        assert!(without.get("relay_version").is_none());

        let legacy = status_json_with_relay_version(&state, &verified, false, Some("")).unwrap();
        assert_eq!(legacy.get("relay_version").and_then(|v| v.as_str()), Some(""));

        let versioned =
            status_json_with_relay_version(&state, &verified, false, Some("cterm-net 0.1.0 abc")).unwrap();
        assert_eq!(
            versioned.get("relay_version").and_then(|v| v.as_str()),
            Some("cterm-net 0.1.0 abc")
        );
    }

    #[test]
    fn propose_set_color_validates_replicates_and_projects() {
        let dir = tempfile::tempdir().unwrap();
        let state = StateDir::open(dir.path().join("remote")).unwrap();
        let founder = state.node_key().unwrap();
        let linux = SecretKey::generate();

        let s1 = create_genesis(
            &founder,
            "mac1",
            true,
            test_relay(),
            vec![MemberRecord {
                id: linux.public(),
                label: "swarmbox".into(),
                role: Role::Member,
                serves: true,
                color: None,
            }],
        )
        .unwrap();

        // Out-of-range color rejected.
        assert!(propose_set_color(&s1, &founder, linux.public(), Some(SERVER_COLOR_COUNT)).is_err());
        // Non-admin rejected.
        assert!(propose_set_color(&s1, &linux, linux.public(), Some(3)).is_err());
        // Unchanged returns Ok(None).
        assert!(propose_set_color(&s1, &founder, linux.public(), None).unwrap().is_none());

        // Set color to 10.
        let e2 = propose_set_color(&s1, &founder, linux.public(), Some(10)).unwrap().unwrap();
        let s2 = verify_next_entry(&s1, &e2).unwrap();
        assert_eq!(s2.members.get(&linux.public()).unwrap().color, Some(10));

        let json = status_json(&state, &s2, false).unwrap();
        let linux_str = linux.public().to_string();
        let member_color = json["members"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"].as_str() == Some(linux_str.as_str()))
            .and_then(|m| m["color"].as_u64());
        assert_eq!(member_color, Some(10));
        let server_color = json["servers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"].as_str() == Some(linux_str.as_str()))
            .and_then(|s| s["color"].as_u64());
        assert_eq!(server_color, Some(10));

        // Updating an existing member's label via propose_add_member(color: None) preserves its color.
        let e_relabel = propose_add_member(
            &s2,
            &founder,
            MemberRecord {
                id: linux.public(),
                label: "swarmbox-renamed".into(),
                role: Role::Member,
                serves: true,
                color: None,
            },
        )
        .unwrap()
        .unwrap();
        let s2_relabeled = verify_next_entry(&s2, &e_relabel).unwrap();
        assert_eq!(s2_relabeled.members.get(&linux.public()).unwrap().color, Some(10));

        // Reset back to auto (None).
        let e3 = propose_set_color(&s2_relabeled, &founder, linux.public(), None).unwrap().unwrap();
        let s3 = verify_next_entry(&s2_relabeled, &e3).unwrap();
        assert_eq!(s3.members.get(&linux.public()).unwrap().color, None);
    }

    #[test]
    fn propose_set_label_validates_replicates_and_projects() {
        let dir = tempfile::tempdir().unwrap();
        let state = StateDir::open(dir.path().join("remote")).unwrap();
        let founder = state.node_key().unwrap();
        let linux = SecretKey::generate();
        let outsider = SecretKey::generate();
        let s1 = create_genesis(
            &founder,
            "cMBP M2",
            true,
            test_relay(),
            vec![MemberRecord {
                id: linux.public(),
                label: "swarmbox".into(),
                role: Role::Member,
                serves: true,
                color: Some(10),
            }],
        )
        .unwrap();

        // Non-admin cannot relabel.
        assert!(propose_set_label(&s1, &linux, linux.public(), "new-box").is_err());
        // Non-member cannot be relabeled.
        assert!(propose_set_label(&s1, &founder, outsider.public(), "ghost").is_err());
        // Empty, whitespace-only, or control-only labels are rejected.
        assert!(propose_set_label(&s1, &founder, founder.public(), "").is_err());
        assert!(propose_set_label(&s1, &founder, founder.public(), "   \t\n").is_err());
        assert!(propose_set_label(&s1, &founder, founder.public(), "\x00\x07").is_err());
        // Unchanged label is a no-op.
        assert!(propose_set_label(&s1, &founder, founder.public(), "cMBP M2").unwrap().is_none());

        // Admin can relabel itself; role, serves, and color are preserved.
        let e2 = propose_set_label(&s1, &founder, founder.public(), "  cMBPM2\n ").unwrap().unwrap();
        let s2 = verify_next_entry(&s1, &e2).unwrap();
        let self_rec = s2.members.get(&founder.public()).unwrap();
        assert_eq!(self_rec.label, "cMBPM2");
        assert_eq!(self_rec.role, Role::Admin);
        assert!(self_rec.serves);

        // Admin can relabel a peer; color is preserved and status_json projects the new name.
        let e3 = propose_set_label(&s2, &founder, linux.public(), "swarmbox-2").unwrap().unwrap();
        let s3 = verify_next_entry(&s2, &e3).unwrap();
        let peer_rec = s3.members.get(&linux.public()).unwrap();
        assert_eq!(peer_rec.label, "swarmbox-2");
        assert_eq!(peer_rec.color, Some(10));

        let json = status_json(&state, &s3, false).unwrap();
        let linux_str = linux.public().to_string();
        let member_label = json["members"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"].as_str() == Some(linux_str.as_str()))
            .and_then(|m| m["label"].as_str());
        assert_eq!(member_label, Some("swarmbox-2"));
        let server_name = json["servers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"].as_str() == Some(linux_str.as_str()))
            .and_then(|s| s["name"].as_str());
        assert_eq!(server_name, Some("swarmbox-2"));
    }
}
