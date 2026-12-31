//! cterm remote access: devices reach each other's `cterm-mux` over iroh (QUIC dialed by public
//! key), directly when they can and through a self-hosted relay otherwise.

pub mod admin;
pub mod control;
pub mod dial;
pub mod endpoint;
#[cfg(feature = "ios-ffi")]
pub mod ffi;
pub mod pair;
#[cfg(feature = "relay")]
pub mod relay;
pub mod serve;
pub mod sleep;
pub mod state;
pub mod swarm;

/// Monotonic `cterm-net <major>.<build>` tag; `Scripts/ship.sh` bumps `<build>`
/// whenever `ctermNet/` sources change, matching `MuxProtocolVersion.daemonBuildTag`.
pub const NET_BUILD_TAG: &str = "cterm-net 1.1";

/// Version string printed by `cterm-net version` and recorded in `serve-ready`.
pub fn build_version() -> String {
    NET_BUILD_TAG.to_string()
}
