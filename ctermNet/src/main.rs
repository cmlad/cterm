//! `cterm-net`: cterm's remote-access helper. cterm runs it the way it runs `ssh`.

use std::{
    net::SocketAddr,
    path::PathBuf,
    process::ExitCode,
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use cterm_net::{
    dial::{self, DialError},
    pair::{self, OFFER_TTL, PairingCode},
    serve::Host,
    state::StateDir,
};
use iroh::EndpointId;

const USAGE: &str = "usage: cterm-net [--state-dir DIR] <command>
  version                          print this build (compared before updating a remote copy)
  id                               print this machine's node id
  serve [--mux PATH]               accept paired devices (runs `cterm-mux proxy` per connection)
  dial [--addr IP:PORT]... <id>    connect stdin/stdout to a host's mux
  offer [--label L] [--wait]       print a pairing code; --wait prints `paired <id> <label>`
  pair [--label L] <code>          pair with a host; prints the host as JSON
  use-relay <url> <ca>             set this machine's relay and its root (base64url, from `relay ca`)
  devices                          list authorized devices
  authorize <id> [label]           authorize a device (when SSH already vouches for it)
  revoke <id>                      remove an authorized device
  relay serve --ip IP [--port P] [--dir DIR]
                                   run the relay on TCP and UDP port P (default 40000); URL https://IP:P
  relay ca --ip IP [--dir DIR]     print the relay's root (base64url)
  relay allow <id> [label] [--dir DIR] | relay revoke <id> [--dir DIR]
exit codes: 1 error, 2 refused (host or relay), 3 unreachable";

struct Args {
    flags: Vec<(String, String)>,
    switches: Vec<String>,
    positional: Vec<String>,
}

impl Args {
    fn parse() -> Result<Self> {
        let (mut flags, mut switches, mut positional) = (Vec::new(), Vec::new(), Vec::new());
        let mut args = std::env::args().skip(1);
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--wait" => switches.push(arg),
                "-h" | "--help" => bail!("{USAGE}"),
                flag if flag.starts_with("--") => {
                    let value = args.next().ok_or_else(|| anyhow!("{flag} needs a value"))?;
                    flags.push((flag[2..].to_string(), value));
                }
                _ => positional.push(arg),
            }
        }
        Ok(Self { flags, switches, positional })
    }

    fn get(&self, name: &str) -> Option<&str> {
        self.flags.iter().rev().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    fn all(&self, name: &str) -> impl Iterator<Item = &str> {
        self.flags.iter().filter(move |(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    fn has(&self, name: &str) -> bool {
        self.switches.iter().any(|s| s == name)
    }

    fn pos(&self, index: usize, what: &str) -> Result<&str> {
        self.positional.get(index).map(String::as_str).ok_or_else(|| anyhow!("missing {what}\n{USAGE}"))
    }

    fn state(&self) -> Result<Arc<StateDir>> {
        let path = match self.get("state-dir") {
            Some(path) => PathBuf::from(path),
            None => StateDir::default_path()?,
        };
        Ok(Arc::new(StateDir::open(path)?))
    }
}

fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_env("CTERM_NET_LOG")
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("off")),
        )
        .with_writer(std::io::stderr)
        .init();
    let runtime = tokio::runtime::Runtime::new().expect("tokio runtime");
    match runtime.block_on(run()) {
        Ok(code) => code,
        Err(err) => {
            eprintln!("cterm-net: {err:#}");
            ExitCode::from(1)
        }
    }
}

async fn run() -> Result<ExitCode> {
    let args = Args::parse()?;
    match args.pos(0, "command")? {
        "version" => {
            println!("cterm-net {} {}", env!("CARGO_PKG_VERSION"), option_env!("CTERM_NET_BUILD").unwrap_or("dev"));
        }
        "id" => {
            println!("{}", args.state()?.node_key()?.public());
        }
        "serve" => {
            let mux = match args.get("mux") {
                Some(path) => PathBuf::from(path),
                None => std::env::current_exe()?.with_file_name("cterm-mux"),
            };
            let host = Host::bind(args.state()?).await?;
            eprintln!("cterm-net: serving {} (mux {})", host.endpoint().id(), mux.display());
            host.run(mux).await?;
        }
        "dial" => {
            let host: EndpointId = args.pos(1, "host id")?.parse().context("host id")?;
            let extra = args.all("addr").map(str::parse).collect::<Result<Vec<SocketAddr>, _>>()?;
            return Ok(match dial_stdio(args.state()?, host, &extra).await {
                Ok(()) => ExitCode::SUCCESS,
                Err(err) => {
                    eprintln!("cterm-net: {err}");
                    ExitCode::from(match err {
                        DialError::Denied(_) => 2,
                        DialError::Unreachable(_) => 3,
                    })
                }
            });
        }
        "offer" => {
            let state = args.state()?;
            let label = match args.get("label") {
                Some(label) => label.to_string(),
                None => hostname(),
            };
            println!("{}", pair::offer(&state, &label, OFFER_TTL)?.encode());
            if args.has("--wait") {
                match pair::wait_offer(&state).await? {
                    Some((id, label)) => println!("paired {id} {label}"),
                    None => {
                        println!("expired");
                        return Ok(ExitCode::from(2));
                    }
                }
            }
        }
        "pair" => {
            let code = PairingCode::decode(args.pos(1, "pairing code")?)?;
            let label = args.get("label").map(str::to_string).unwrap_or_else(hostname);
            if !pair::pair(args.state()?, &code, &label).await? {
                eprintln!("cterm-net: the host refused the pairing code (used, expired or wrong)");
                return Ok(ExitCode::from(2));
            }
            let json = serde_json::json!({
                "id": code.id.to_string(),
                "name": code.name,
                "addrs": code.addrs.iter().map(ToString::to_string).collect::<Vec<_>>(),
                "relay": code.relay.as_ref().map(|(url, _)| url.to_string()),
            });
            println!("{json}");
        }
        "use-relay" => {
            let url: iroh::RelayUrl = args.pos(1, "relay URL")?.parse().context("relay URL")?;
            let ca = data_encoding::BASE64URL_NOPAD
                .decode(args.pos(2, "relay root")?.as_bytes())
                .context("relay root")?;
            args.state()?.set_relay(&url, &ca)?;
        }
        "devices" => {
            for (id, label) in args.state()?.devices()? {
                println!("{id} {label}");
            }
        }
        "authorize" => {
            let id: EndpointId = args.pos(1, "device id")?.parse().context("device id")?;
            args.state()?.authorize(&id, args.positional.get(2).map(String::as_str).unwrap_or("device"))?;
        }
        "revoke" => {
            let id: EndpointId = args.pos(1, "device id")?.parse().context("device id")?;
            if !args.state()?.revoke(&id)? {
                bail!("{id} is not an authorized device");
            }
        }
        "relay" => return relay(&args).await,
        other => bail!("unknown command {other:?}\n{USAGE}"),
    }
    Ok(ExitCode::SUCCESS)
}

/// Carries stdin/stdout over a mux stream to `host` until either side ends.
async fn dial_stdio(state: Arc<StateDir>, host: EndpointId, extra: &[SocketAddr]) -> Result<(), DialError> {
    let stream = dial::connect(state, host, extra, Duration::from_secs(20)).await?;
    let dial::MuxStream { endpoint, conn, mut send, mut recv } = stream;
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut tokio::io::stdin(), &mut send).await;
        let _ = send.finish();
    });
    let mut stdout = tokio::io::stdout();
    let down = tokio::io::copy(&mut recv, &mut stdout).await;
    up.abort();
    let refused = dial::closed_error(&conn);
    conn.close(0u32.into(), b"");
    endpoint.close().await;
    match (refused, down) {
        (Some(err), _) => Err(err),
        (None, Ok(_)) => Ok(()),
        (None, Err(err)) => Err(DialError::Unreachable(format!("connection lost: {err}"))),
    }
}

fn hostname() -> String {
    let mut buf = [0u8; 256];
    // SAFETY: the buffer is valid for its length; gethostname NUL-terminates on success.
    if unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) } == 0 {
        let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        let name = String::from_utf8_lossy(&buf[..end]);
        return name.trim_end_matches(".local").to_string();
    }
    "device".into()
}

#[cfg(feature = "relay")]
async fn relay(args: &Args) -> Result<ExitCode> {
    use cterm_net::relay;
    let dir = match args.get("dir") {
        Some(dir) => PathBuf::from(dir),
        None => PathBuf::from(std::env::var_os("HOME").context("HOME is not set")?).join(".config/cterm-relay"),
    };
    let ip = || -> Result<std::net::IpAddr> {
        args.get("ip").ok_or_else(|| anyhow!("--ip is required"))?.parse().context("--ip")
    };
    match args.pos(1, "relay command")? {
        "serve" => {
            let port: u16 = args.get("port").map_or(Ok(relay::DEFAULT_PORT), str::parse).context("--port")?;
            let listen = std::net::SocketAddr::from(([0, 0, 0, 0], port));
            let mut server = relay::spawn(ip()?, &dir, listen).await?;
            eprintln!("cterm-net relay: https {:?}, quic {:?}", server.https_addr(), server.quic_addr());
            server.join().await??;
        }
        "ca" => println!("{}", data_encoding::BASE64URL_NOPAD.encode(&relay::root(&dir, ip()?)?)),
        "allow" => {
            let id: EndpointId = args.pos(2, "node id")?.parse().context("node id")?;
            relay::allow(&dir, &id, args.positional.get(3).map(String::as_str).unwrap_or("device"))?;
        }
        "revoke" => {
            let id: EndpointId = args.pos(2, "node id")?.parse().context("node id")?;
            relay::revoke(&dir, &id)?;
        }
        other => bail!("unknown relay command {other:?}\n{USAGE}"),
    }
    Ok(ExitCode::SUCCESS)
}

#[cfg(not(feature = "relay"))]
async fn relay(_args: &Args) -> Result<ExitCode> {
    bail!("this cterm-net was built without the relay")
}
