//! Binding this machine's iroh endpoint: its key, its relay (pinned to the relay's own root),
//! and mDNS so machines on the same network find each other without the relay.

use anyhow::Result;
use iroh::{Endpoint, RelayConfig, RelayMap, RelayMode, endpoint::presets, tls::CaTlsConfig};
use iroh_relay::RelayQuicConfig;
use iroh_mdns_address_lookup::MdnsAddressLookup;
use rustls_pki_types::CertificateDer;

use crate::state::StateDir;

/// ALPN of a mux connection: one bidirectional stream carrying the mux protocol.
pub const MUX_ALPN: &[u8] = b"cterm/mux/1";
/// ALPN of a pairing exchange.
pub const PAIR_ALPN: &[u8] = b"cterm/pair/1";

/// Whether the endpoint links to the relay.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Relay {
    /// The relay in the state directory, if one is configured.
    Configured,
    /// No relay: direct addresses and mDNS only (pairing).
    Off,
}

/// Binds this machine's endpoint, accepting `alpns`.
pub async fn bind(state: &StateDir, alpns: &[&[u8]], relay: Relay) -> Result<Endpoint> {
    let custom_relay = if relay == Relay::Configured
        && let Some(url) = state.relay()?
    {
        let ca = state
            .relay_ca()?
            .ok_or_else(|| anyhow::anyhow!("relay is set but relay-ca.der is missing"))?;
        Some((url, ca))
    } else {
        None
    };
    bind_with_relay(state, alpns, custom_relay).await
}

/// Binds this machine's endpoint with an optional explicit `(relay_url, ca_der)` pair
/// (used when joining a mesh remotely before local relay files are installed).
pub async fn bind_with_relay(
    state: &StateDir,
    alpns: &[&[u8]],
    custom_relay: Option<(iroh::RelayUrl, Vec<u8>)>,
) -> Result<Endpoint> {
    let mut builder = Endpoint::builder(presets::Minimal)
        .secret_key(state.node_key()?)
        .alpns(alpns.iter().map(|a| a.to_vec()).collect())
        .address_lookup(MdnsAddressLookup::builder());
    if let Some((url, ca)) = custom_relay {
        // The relay serves QUIC address discovery on the UDP port matching its HTTPS port.
        let quic_port = url.port_or_known_default().unwrap_or(443);
        let mut config = RelayConfig::from(url);
        config.quic = Some(RelayQuicConfig::new(quic_port));
        builder = builder
            .relay_mode(RelayMode::Custom(RelayMap::from_iter([config])))
            .ca_tls_config(CaTlsConfig::custom_roots([CertificateDer::from(ca)]));
    }
    Ok(builder.bind().await?)
}
