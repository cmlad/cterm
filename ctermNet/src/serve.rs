//! `cterm-net serve`: accepts connections from paired devices and hands each one to
//! `cterm-mux proxy`, exactly as sshd does for the SSH transport. Unknown devices are closed
//! right after the handshake, before anything is started.

use std::{
    path::{Path, PathBuf},
    process::Stdio,
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result};
use iroh::{Endpoint, Watcher, endpoint::Connection};
use tokio::process::Command;

use crate::{
    endpoint::{self, MUX_ALPN, PAIR_ALPN, Relay},
    pair,
    state::{StateDir, write_private},
};

/// Application close code: the device is not in `authorized_devices`.
pub const CLOSE_NOT_AUTHORIZED: u32 = 1;
/// Application close code: the host could not start `cterm-mux proxy`.
pub const CLOSE_MUX_FAILED: u32 = 2;

pub struct Host {
    endpoint: Endpoint,
    state: Arc<StateDir>,
}

impl Host {
    /// Binds this machine's endpoint for serving and keeps `serve-addrs` (the direct addresses
    /// pairing codes advertise) current.
    pub async fn bind(state: Arc<StateDir>) -> Result<Self> {
        let endpoint = endpoint::bind(&state, &[MUX_ALPN, PAIR_ALPN], Relay::Configured).await?;
        let watcher_state = state.clone();
        let mut addrs = endpoint.watch_addr();
        tokio::spawn(async move {
            loop {
                let text: String = addrs
                    .get()
                    .ip_addrs()
                    .map(|addr| format!("{addr}\n"))
                    .collect();
                if let Err(err) = write_private(&watcher_state.path("serve-addrs"), text.as_bytes()) {
                    eprintln!("cterm-net: writing serve-addrs: {err:#}");
                }
                if addrs.updated().await.is_err() {
                    return;
                }
            }
        });
        Ok(Self { endpoint, state })
    }

    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    /// Serves until the endpoint closes. Each mux connection runs `mux_exe proxy`.
    pub async fn run(self, mux_exe: PathBuf) -> Result<()> {
        let mux_exe = Arc::new(mux_exe);
        while let Some(incoming) = self.endpoint.accept().await {
            let state = self.state.clone();
            let mux_exe = mux_exe.clone();
            tokio::spawn(async move {
                let conn = match incoming.accept() {
                    Ok(accepting) => match accepting.await {
                        Ok(conn) => conn,
                        Err(err) => return eprintln!("cterm-net: handshake failed: {err}"),
                    },
                    Err(err) => return eprintln!("cterm-net: accept failed: {err}"),
                };
                let remote = conn.remote_id();
                let result = match conn.alpn() {
                    MUX_ALPN => serve_mux(&state, conn, &mux_exe).await,
                    PAIR_ALPN => pair::accept(&state, conn).await,
                    _ => Ok(()),
                };
                if let Err(err) = result {
                    eprintln!("cterm-net: {remote}: {err:#}");
                }
            });
        }
        Ok(())
    }
}

async fn serve_mux(state: &StateDir, conn: Connection, mux_exe: &Path) -> Result<()> {
    let remote = conn.remote_id();
    if !state.is_authorized(&remote)? {
        eprintln!("cterm-net: refused {remote}: not in authorized_devices");
        conn.close(CLOSE_NOT_AUTHORIZED.into(), b"device not authorized");
        return Ok(());
    }
    let (mut send, mut recv) = conn.accept_bi().await.context("waiting for the mux stream")?;
    let mut child = match Command::new(mux_exe)
        .arg("proxy")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(child) => child,
        Err(err) => {
            conn.close(CLOSE_MUX_FAILED.into(), b"cannot start cterm-mux");
            return Err(err).with_context(|| format!("starting {} proxy", mux_exe.display()));
        }
    };
    eprintln!("cterm-net: {remote} attached");
    let mut child_in = child.stdin.take().expect("piped stdin");
    let mut child_out = child.stdout.take().expect("piped stdout");
    // Device → mux. Ends when the device finishes its stream or the connection drops; closing
    // the child's stdin then makes `cterm-mux proxy` exit.
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut recv, &mut child_in).await;
    });
    // Mux → device. Ends when `cterm-mux proxy` exits.
    let _ = tokio::io::copy(&mut child_out, &mut send).await;
    let _ = send.finish();
    up.abort();
    let _ = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
    eprintln!("cterm-net: {remote} detached");
    Ok(())
}
