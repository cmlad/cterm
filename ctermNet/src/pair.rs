//! Pairing: a one-time code that lets a new device into a host's `authorized_devices`.
//!
//! The host's app runs `cterm-net offer`, which writes a short-lived offer (`pairing`) and prints
//! a code: the host's node id, its direct addresses, its relay and the relay's root, and the
//! secret. The device runs `cterm-net pair <code>`, which dials those direct addresses only (the
//! relay would refuse an unpaired device, and the secret never crosses it) and presents the
//! secret. The host's `cterm-net serve` checks it, adds the device and records the result in
//! `pairing.done` for the waiting offer.

use std::{
    net::SocketAddr,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::{BASE64URL_NOPAD, HEXLOWER};
use iroh::{EndpointAddr, EndpointId, RelayUrl, endpoint::Connection};
use tokio::sync::Mutex;

use crate::{
    endpoint::{self, PAIR_ALPN, Relay},
    state::{StateDir, read_private, sanitize_label, write_private},
};

/// How long an offer stays valid.
pub const OFFER_TTL: Duration = Duration::from_secs(10 * 60);
/// Wrong secrets an offer takes before it is withdrawn.
const MAX_FAILURES: u32 = 5;
const MAX_REQUEST: usize = 1024;

/// Serializes offer checks within the serving process.
static OFFER_LOCK: Mutex<()> = Mutex::const_new(());

/// What a device learns from a pairing code.
#[derive(Debug, Clone, PartialEq)]
pub struct PairingCode {
    pub id: EndpointId,
    pub name: String,
    pub secret: String,
    pub addrs: Vec<SocketAddr>,
    pub relay: Option<(RelayUrl, Vec<u8>)>,
}

impl PairingCode {
    pub fn encode(&self) -> String {
        let mut query = url::form_urlencoded::Serializer::new(String::new());
        query.append_pair("v", "1");
        query.append_pair("id", &self.id.to_string());
        query.append_pair("name", &self.name);
        query.append_pair("s", &self.secret);
        for addr in &self.addrs {
            query.append_pair("addr", &addr.to_string());
        }
        if let Some((url, ca)) = &self.relay {
            query.append_pair("relay", url.as_str());
            query.append_pair("ca", &BASE64URL_NOPAD.encode(ca));
        }
        format!("cterm://pair?{}", query.finish())
    }

    pub fn decode(code: &str) -> Result<Self> {
        let url = url::Url::parse(code.trim()).context("not a pairing code")?;
        if url.scheme() != "cterm" || url.host_str() != Some("pair") {
            bail!("not a pairing code");
        }
        let (mut id, mut name, mut secret, mut relay, mut ca, mut addrs) =
            (None, String::new(), None, None, None, Vec::new());
        let mut version = None;
        for (key, value) in url.query_pairs() {
            match key.as_ref() {
                "v" => version = Some(value.into_owned()),
                "id" => id = Some(value.parse::<EndpointId>().context("bad host id")?),
                "name" => name = value.into_owned(),
                "s" => secret = Some(value.into_owned()),
                "addr" => addrs.push(value.parse().context("bad address")?),
                "relay" => relay = Some(value.parse::<RelayUrl>().context("bad relay URL")?),
                "ca" => ca = Some(BASE64URL_NOPAD.decode(value.as_bytes()).context("bad relay root")?),
                _ => {}
            }
        }
        if version.as_deref() != Some("1") {
            bail!("unsupported pairing code version");
        }
        Ok(Self {
            id: id.ok_or_else(|| anyhow!("pairing code has no host id"))?,
            name,
            secret: secret.ok_or_else(|| anyhow!("pairing code has no secret"))?,
            addrs,
            relay: relay.zip(ca),
        })
    }
}

#[derive(Debug, Default)]
struct Offer {
    secret: String,
    expires: u64,
    label: String,
    failures: u32,
}

impl Offer {
    fn read(state: &StateDir) -> Result<Option<Self>> {
        let Some(bytes) = read_private(&state.path("pairing"))? else { return Ok(None) };
        let mut offer = Offer::default();
        for line in String::from_utf8_lossy(&bytes).lines() {
            let (key, value) = line.split_once(' ').unwrap_or((line, ""));
            match key {
                "secret" => offer.secret = value.into(),
                "expires" => offer.expires = value.parse().unwrap_or(0),
                "label" => offer.label = value.into(),
                "failures" => offer.failures = value.parse().unwrap_or(0),
                _ => {}
            }
        }
        Ok(Some(offer))
    }

    fn write(&self, state: &StateDir) -> Result<()> {
        let text = format!(
            "secret {}\nexpires {}\nlabel {}\nfailures {}\n",
            self.secret, self.expires, self.label, self.failures
        );
        write_private(&state.path("pairing"), text.as_bytes())
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn remove(state: &StateDir, name: &str) {
    let _ = std::fs::remove_file(state.path(name));
}

/// Creates a new offer (replacing any earlier one) and returns its code. The host's
/// `cterm-net serve` must be running: the code carries the addresses it listens on.
pub fn offer(state: &StateDir, label: &str, ttl: Duration) -> Result<PairingCode> {
    let addrs: Vec<SocketAddr> = read_private(&state.path("serve-addrs"))?
        .map(|bytes| {
            String::from_utf8_lossy(&bytes).lines().filter_map(|l| l.trim().parse().ok()).take(8).collect()
        })
        .unwrap_or_default();
    if addrs.is_empty() {
        bail!("remote access is not running on this machine (no serve-addrs)");
    }
    let mut secret = [0u8; 16];
    getrandom::fill(&mut secret).map_err(|err| anyhow!("random secret: {err}"))?;
    let secret = HEXLOWER.encode(&secret);
    let label = sanitize_label(label);
    remove(state, "pairing.done");
    Offer { secret: secret.clone(), expires: now() + ttl.as_secs(), label: label.clone(), failures: 0 }
        .write(state)?;
    let relay = match (state.relay()?, state.relay_ca()?) {
        (Some(url), Some(ca)) => Some((url, ca)),
        _ => None,
    };
    Ok(PairingCode { id: state.node_key()?.public(), name: label, secret, addrs, relay })
}

/// Waits until the current offer is used (returning the new device), withdrawn or expired.
pub async fn wait_offer(state: &StateDir) -> Result<Option<(EndpointId, String)>> {
    loop {
        if let Some(bytes) = read_private(&state.path("pairing.done"))? {
            remove(state, "pairing.done");
            let text = String::from_utf8_lossy(&bytes);
            let (id, label) = text.trim().split_once(' ').unwrap_or((text.trim(), ""));
            return Ok(Some((id.parse().context("pairing.done")?, label.to_string())));
        }
        match Offer::read(state)? {
            Some(offer) if offer.expires > now() => {}
            Some(_) => {
                remove(state, "pairing");
                return Ok(None);
            }
            None => return Ok(None),
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// Host side of a pairing exchange.
pub(crate) async fn accept(state: &StateDir, conn: Connection) -> Result<()> {
    let remote = conn.remote_id();
    let (mut send, mut recv) = conn.accept_bi().await?;
    let request = recv.read_to_end(MAX_REQUEST).await.context("reading pairing request")?;
    let request = String::from_utf8_lossy(&request);
    let (mut secret, mut label) = ("", "");
    for line in request.lines() {
        match line.split_once(' ') {
            Some(("secret", value)) => secret = value,
            Some(("label", value)) => label = value,
            _ => {}
        }
    }
    let accepted = {
        let _guard = OFFER_LOCK.lock().await;
        match Offer::read(state)? {
            Some(offer) if offer.expires > now() && constant_time_eq(offer.secret.as_bytes(), secret.as_bytes()) => {
                let label = sanitize_label(label);
                state.authorize(&remote, &label)?;
                write_private(&state.path("pairing.done"), format!("{remote} {label}\n").as_bytes())?;
                remove(state, "pairing");
                eprintln!("cterm-net: paired {remote} ({label})");
                true
            }
            Some(mut offer) if offer.expires > now() => {
                offer.failures += 1;
                if offer.failures >= MAX_FAILURES {
                    remove(state, "pairing");
                } else {
                    offer.write(state)?;
                }
                false
            }
            _ => false,
        }
    };
    if !accepted {
        eprintln!("cterm-net: refused pairing from {remote}");
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    send.write_all(if accepted { b"ok\n" } else { b"denied\n" }).await?;
    send.finish()?;
    let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    Ok(())
}

/// Device side: presents the code's secret to the host. On success, adopts the host's relay
/// (when this device has none yet) and returns the code it paired with.
pub async fn pair(state: Arc<StateDir>, code: &PairingCode, label: &str) -> Result<bool> {
    if code.addrs.is_empty() {
        bail!("the pairing code has no address to reach the host at");
    }
    let endpoint = endpoint::bind(&state, &[], Relay::Off).await?;
    let addr = EndpointAddr::new(code.id).with_addrs(code.addrs.iter().map(|a| iroh::TransportAddr::Ip(*a)));
    let conn = tokio::time::timeout(Duration::from_secs(10), endpoint.connect(addr, PAIR_ALPN))
        .await
        .map_err(|_| anyhow!("the host did not answer at {:?}; pair on the same network", code.addrs))??;
    let (mut send, mut recv) = conn.open_bi().await?;
    let request = format!("secret {}\nlabel {}\n", code.secret, sanitize_label(label));
    send.write_all(request.as_bytes()).await?;
    send.finish()?;
    let reply = recv.read_to_end(64).await.context("reading pairing reply")?;
    conn.close(0u32.into(), b"");
    endpoint.close().await;
    if reply != b"ok\n" {
        return Ok(false);
    }
    if state.relay()?.is_none()
        && let Some((url, ca)) = &code.relay
    {
        state.set_relay(url, ca)?;
    }
    Ok(true)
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
            relay: Some(("https://5.78.200.10:3341".parse().unwrap(), vec![1, 2, 3, 250])),
        };
        assert_eq!(PairingCode::decode(&code.encode()).unwrap(), code);
    }
}
