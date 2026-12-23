//! Binding this machine's iroh endpoint: its key and pinned relay transport.

use anyhow::{Result, bail};
use iroh::{Endpoint, RelayConfig, RelayMap, RelayMode, endpoint::presets, tls::CaTlsConfig};
use iroh_mdns_address_lookup::MdnsAddressLookup;
use iroh_relay::RelayQuicConfig;
use rustls_pki_types::CertificateDer;

use crate::state::StateDir;

/// ALPN of a mux connection: one bidirectional stream carrying the mux protocol.
pub const MUX_ALPN: &[u8] = b"cterm/mux/1";
/// ALPN of an admin connection: one bidirectional stream carrying a single admin RPC
/// (host info, binary install, or daemon restart), restricted to swarm Admins.
pub const ADMIN_ALPN: &[u8] = b"cterm/admin/1";

/// Transport policy for the bound endpoint.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Relay {
    /// Relay-only: outbound connections to the pinned relay, zero bound IP sockets, no mDNS.
    Configured,
    /// Direct IP transports and mDNS only, no relay.
    Off,
    /// Configured pinned relay (with QUIC address discovery) plus direct IP transports.
    ConfiguredWithDirect,
}

/// Binds this machine's endpoint, accepting `alpns`.
pub async fn bind(state: &StateDir, alpns: &[&[u8]], relay: Relay) -> Result<Endpoint> {
    let mut builder = Endpoint::builder(presets::Minimal)
        .secret_key(state.node_key()?)
        .alpns(alpns.iter().map(|a| a.to_vec()).collect());

    match relay {
        Relay::Configured => {
            let Some(url) = state.relay()? else {
                bail!("no relay configured");
            };
            let ca = state
                .relay_ca()?
                .ok_or_else(|| anyhow::anyhow!("relay is set but relay-ca.der is missing"))?;
            let mut config = RelayConfig::from(url);
            config.quic = None;
            builder = builder
                .clear_ip_transports()
                .relay_mode(RelayMode::Custom(RelayMap::from_iter([config])))
                .ca_tls_config(CaTlsConfig::custom_roots([CertificateDer::from(ca)]));
        }
        Relay::Off => {
            builder = builder.address_lookup(MdnsAddressLookup::builder());
        }
        Relay::ConfiguredWithDirect => {
            let Some(url) = state.relay()? else {
                bail!("no relay configured");
            };
            let ca = state
                .relay_ca()?
                .ok_or_else(|| anyhow::anyhow!("relay is set but relay-ca.der is missing"))?;
            let quic_port = url.port_or_known_default().unwrap_or(443);
            let mut config = RelayConfig::from(url);
            config.quic = Some(RelayQuicConfig::new(quic_port));
            builder = builder
                .address_lookup(MdnsAddressLookup::builder())
                .relay_mode(RelayMode::Custom(RelayMap::from_iter([config])))
                .ca_tls_config(CaTlsConfig::custom_roots([CertificateDer::from(ca)]));
        }
    }

    Ok(builder.bind().await?)
}
