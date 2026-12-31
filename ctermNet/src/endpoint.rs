//! Binding this machine's iroh endpoint: its key, pinned relay (with QUIC address discovery),
//! and direct IP transports for hole-punching.

use std::net::{Ipv4Addr, Ipv6Addr, SocketAddrV4, SocketAddrV6};

use anyhow::{Result, bail};
use std::sync::Arc;

use iroh::{
    Endpoint, RelayConfig, RelayMap, RelayMode, RelayUrl,
    endpoint::{BindOpts, presets},
    tls::CaTlsConfig,
};
use iroh_mdns_address_lookup::MdnsAddressLookup;
use iroh_relay::RelayQuicConfig;
use rustls_pki_types::CertificateDer;

use crate::state::StateDir;

/// ALPN of a mux connection: one bidirectional stream carrying the mux protocol.
pub const MUX_ALPN: &[u8] = b"cterm/mux/1";
/// ALPN of an admin connection: one bidirectional stream carrying a single admin RPC
/// (host info, binary install, or daemon restart), restricted to swarm Admins.
pub const ADMIN_ALPN: &[u8] = b"cterm/admin/1";

/// Default UDP port range tried by `cterm-net serve` when `--port` is omitted (right after
/// relay `40000` and control `40001`). A single-user host always binds `40002`; multi-user
/// hosts on the same IP step up (`40003`, …) without colliding.
pub const DEFAULT_SERVE_PORT_START: u16 = 40002;
pub const DEFAULT_SERVE_PORT_END: u16 = 40016;

/// Transport policy for the bound endpoint.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Relay {
    /// Pinned relay (with QUIC address discovery) plus direct IP transports for hole-punching
    /// (no mDNS multicast).
    Configured,
    /// Direct IP transports and mDNS only, no relay.
    Off,
}

/// Builds the pinned `RelayConfig` (with QUIC address discovery) from `state`, if configured.
pub fn configured_relay(state: &StateDir) -> Result<Option<(RelayUrl, Arc<RelayConfig>)>> {
    let Some(url) = state.relay()? else {
        return Ok(None);
    };
    let quic_port = url.port_or_known_default().unwrap_or(443);
    let mut config = RelayConfig::from(url.clone());
    config.quic = Some(RelayQuicConfig::new(quic_port));
    Ok(Some((url, Arc::new(config))))
}

/// Binds this machine's endpoint on an ephemeral UDP port, accepting `alpns`.
pub async fn bind(state: &StateDir, alpns: &[&[u8]], relay: Relay) -> Result<Endpoint> {
    bind_with_port(state, alpns, relay, None).await
}

/// Binds this machine's endpoint, optionally pinning its UDP socket to `port` (`None` or `Some(0)`
/// uses an ephemeral OS-assigned port).
pub async fn bind_with_port(
    state: &StateDir,
    alpns: &[&[u8]],
    relay: Relay,
    port: Option<u16>,
) -> Result<Endpoint> {
    let mut builder = Endpoint::builder(presets::Minimal)
        .secret_key(state.node_key()?)
        .alpns(alpns.iter().map(|a| a.to_vec()).collect());

    if let Some(p) = port.filter(|&p| p != 0) {
        builder = builder
            .clear_ip_transports()
            .bind_addr(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, p))?
            .bind_addr_with_opts(
                SocketAddrV6::new(Ipv6Addr::UNSPECIFIED, p, 0, 0),
                BindOpts::default().set_is_required(false),
            )?;
    }

    match relay {
        Relay::Configured => {
            let Some((_url, config)) = configured_relay(state)? else {
                bail!("no relay configured");
            };
            let ca = state
                .relay_ca()?
                .ok_or_else(|| anyhow::anyhow!("relay is set but relay-ca.der is missing"))?;
            builder = builder
                .relay_mode(RelayMode::Custom(RelayMap::from_iter([(*config).clone()])))
                .ca_tls_config(CaTlsConfig::custom_roots([CertificateDer::from(ca)]));
        }
        Relay::Off => {
            builder = builder.address_lookup(MdnsAddressLookup::builder());
        }
    }

    Ok(builder.bind().await?)
}
