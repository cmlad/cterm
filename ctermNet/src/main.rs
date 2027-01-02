//! `cterm-net`: cterm's remote-access helper. cterm runs it the way it runs `ssh`.

use std::{
    io::{Read, Write},
    net::SocketAddr,
    path::PathBuf,
    process::ExitCode,
    sync::Arc,
    time::Duration,
};

use anyhow::{Context, Result, anyhow, bail};
use cterm_net::{
    admin::{self, AdminTarget},
    control::{ControlClient, ControlError, LeaseConfig, LeaseEvent, RevokeReason, spawn_lease_watcher},
    dial::{self, DialError},
    pair::{self, OFFER_TTL, PairingCode},
    serve::Host,
    state::StateDir,
    swarm::{self, MemberRecord, RelayInfo, Role},
};
use iroh::EndpointId;

const USAGE: &str = "usage: cterm-net [--state-dir DIR] <command>
  version                          print this build (compared before updating a remote copy)
  id                               print this machine's node id
  serve [--mux PATH] [--port P]    accept swarm members (runs `cterm-mux proxy` per connection; default UDP 40002..40016)
  dial [--addr IP:PORT]... <id>    connect stdin/stdout to a swarm host's mux
  peer-info <id>                   query a swarm host's OS, arch, and cterm-{net,mux} versions
  peer-info-batch <id>...          query multiple swarm hosts over one shared endpoint (NDJSON)
  peer-install <id> <mux|net> <path>
                                   atomically install a Linux binary on a swarm host (admin only)
  peer-restart <id> <mux|net>      restart cterm-mux or cterm-net on a swarm host (admin only)
  offer [--label L]                print a v=2 join code and wait, printing pending/paired events
  offer-cancel [--secret S]        invalidate an offer; reports admissions already submitted
  offer-reconcile                  settle an interrupted approval and print its outcome
  offer-decide --secret S --id ID (--approve | --reject)
                                   approve or reject a pending join request
  pair [--label L] [--serves] [--expect-id ID] <code>
                                   join a swarm via a v=2 join code; prints status JSON
  swarm init --label L [--serves] [--out PATH]
  swarm verify [--in PATH]         verify a swarm.log (file or stdin)
  swarm install-log [--in PATH] [--expect-self ID]
                                   verify and install swarm.log
  swarm status [--refresh] [--strict] [--timeout MS]
  swarm add-linux --id ID --label L
  swarm kick <id>
  swarm leave [--forget-only]       revoke this node and reset locally; --forget-only skips revocation
  swarm set-serves <true|false>
  swarm set-color <id> <0..15|auto>
  swarm set-label <id|self> <label>
  swarm watch                      stream verified status JSON lines on membership changes
  use-relay <url> <ca>             set this machine's relay and its root (base64url, from `relay ca`)
  relay serve --ip IP [--port P] [--dir DIR]
                                   run relay on TCP/UDP port P (default 40000) + control on TCP P+1
  relay ca --ip IP [--dir DIR]     print the relay's root (base64url)
  relay init-swarm [--dir DIR] [--in PATH]
exit codes: 1 error, 2 refused/revoked, 3 unreachable";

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
                "--serves" | "--refresh" | "--strict" | "--approve" | "--reject"
                | "--forget-only" => {
                    switches.push(arg)
                }
                "-h" | "--help" => bail!("{USAGE}"),
                "--" => {
                    positional.extend(args);
                    break;
                }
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
            println!("{}", cterm_net::build_version());
        }
        "id" => {
            println!("{}", args.state()?.node_key()?.public());
        }
        "serve" => {
            let mux = match args.get("mux") {
                Some(path) => PathBuf::from(path),
                None => std::env::current_exe()?.with_file_name("cterm-mux"),
            };
            let port: Option<u16> = match args.get("port") {
                Some(raw) => Some(raw.parse().context("--port")?),
                None => None,
            };
            let host = Host::bind_with_port(args.state()?, port).await?;
            let udp_ports: Vec<u16> = host.endpoint().bound_sockets().iter().map(|a| a.port()).collect();
            eprintln!(
                "cterm-net: serving {} (mux {}, udp {:?})",
                host.endpoint().id(),
                mux.display(),
                udp_ports
            );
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
        "peer-info" => {
            let host: EndpointId = args.pos(1, "host id")?.parse().context("host id")?;
            return Ok(match admin::peer_info(args.state()?, host, Duration::from_secs(15)).await {
                Ok(info) => {
                    println!("{}", serde_json::to_string(&info)?);
                    ExitCode::SUCCESS
                }
                Err(err) => {
                    eprintln!("cterm-net: {err}");
                    ExitCode::from(match err {
                        DialError::Denied(_) => 2,
                        DialError::Unreachable(_) => 3,
                    })
                }
            });
        }
        "peer-info-batch" => {
            if args.positional.len() < 2 {
                bail!("missing host id\n{USAGE}");
            }
            let hosts = args.positional[1..]
                .iter()
                .map(|raw| raw.parse().context("host id"))
                .collect::<Result<Vec<EndpointId>>>()?;
            admin::peer_info_batch(args.state()?, &hosts, Duration::from_secs(15)).await?;
        }
        "peer-install" => {
            let host: EndpointId = args.pos(1, "host id")?.parse().context("host id")?;
            let target = AdminTarget::parse(args.pos(2, "target (mux|net)")?)?;
            let path = PathBuf::from(args.pos(3, "binary path")?);
            return Ok(
                match admin::peer_install(args.state()?, host, target, &path, Duration::from_secs(120)).await {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(err) => {
                        eprintln!("cterm-net: {err}");
                        ExitCode::from(match err {
                            DialError::Denied(_) => 2,
                            DialError::Unreachable(_) => 3,
                        })
                    }
                },
            );
        }
        "peer-restart" => {
            let host: EndpointId = args.pos(1, "host id")?.parse().context("host id")?;
            let target = AdminTarget::parse(args.pos(2, "target (mux|net)")?)?;
            return Ok(
                match admin::peer_restart(args.state()?, host, target, Duration::from_secs(30)).await {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(err) => {
                        eprintln!("cterm-net: {err}");
                        ExitCode::from(match err {
                            DialError::Denied(_) => 2,
                            DialError::Unreachable(_) => 3,
                        })
                    }
                },
            );
        }
        "offer" => {
            let state = args.state()?;
            let label = match args.get("label") {
                Some(label) => label.to_string(),
                None => hostname(),
            };
            let code = pair::offer(&state, &label, OFFER_TTL).await?;
            println!("{}", code.encode());
            let _ = std::io::stdout().flush();
            let wait_secret = code.secret.clone();
            match pair::wait_offer(&state, &wait_secret, |id, label, serves| {
                let ev = serde_json::json!({
                    "event": "pending",
                    "secret": wait_secret,
                    "id": id.to_string(),
                    "label": label,
                    "serves": serves,
                });
                println!("{ev}");
                let _ = std::io::stdout().flush();
            })
            .await?
            {
                Some((id, label)) => {
                    println!("paired {id} {label}");
                    let _ = std::io::stdout().flush();
                }
                None => {
                    println!("expired");
                    let _ = std::io::stdout().flush();
                    return Ok(ExitCode::from(2));
                }
            }
        }
        "offer-cancel" => {
            let state = args.state()?;
            pair::cancel_offer_matching(&state, args.get("secret")).await?;
        }
        "offer-reconcile" => {
            let state = args.state()?;
            if let Some((id, label, admitted)) = pair::reconcile_offer(&state).await? {
                println!("{}", serde_json::json!({
                    "id": id.to_string(), "label": label, "admitted": admitted,
                }));
            }
        }
        "offer-decide" => {
            let secret = args.get("secret").ok_or_else(|| anyhow!("--secret is required"))?;
            let id: EndpointId = args
                .get("id")
                .ok_or_else(|| anyhow!("--id is required"))?
                .parse()
                .context("--id")?;
            let approve = args.has("--approve");
            let reject = args.has("--reject");
            if approve == reject {
                bail!("exactly one of --approve or --reject is required");
            }
            let state = args.state()?;
            pair::decide_offer(&state, secret, id, approve)?;
        }
        "pair" => {
            let code = PairingCode::decode(args.pos(1, "pairing code")?)?;
            let label = args.get("label").map(str::to_string).unwrap_or_else(hostname);
            let serves = args.has("--serves");
            let expect_id = args
                .get("expect-id")
                .map(|s| s.parse::<EndpointId>().context("--expect-id"))
                .transpose()?;
            let state = args.state()?;
            let Some(verified) = pair::join(state.clone(), &code, &label, serves, expect_id).await? else {
                eprintln!("cterm-net: the host refused the join code (denied, used, expired or wrong)");
                return Ok(ExitCode::from(2));
            };
            let json = swarm::status_json(&state, &verified, false)?;
            println!("{json}");
        }
        "swarm" => return swarm_cmd(&args).await,
        "use-relay" => {
            let url: iroh::RelayUrl = args.pos(1, "relay URL")?.parse().context("relay URL")?;
            let ca = data_encoding::BASE64URL_NOPAD
                .decode(args.pos(2, "relay root")?.as_bytes())
                .context("relay root")?;
            args.state()?.set_relay(&url, &ca)?;
        }
        "relay" => return relay(&args).await,
        other => bail!("unknown command {other:?}\n{USAGE}"),
    }
    Ok(ExitCode::SUCCESS)
}

/// Carries stdin/stdout over a mux stream to `host` until either side ends.
async fn dial_stdio(state: Arc<StateDir>, host: EndpointId, extra: &[SocketAddr]) -> Result<(), DialError> {
    let timeout = Duration::from_secs(20);
    if let Some(result) = dial::dial_stdio_via_proxy(&state, host, extra, timeout).await {
        return result;
    }
    let stream = dial::connect(state, host, extra, timeout).await?;
    let dial::MuxStream { endpoint, conn, mut send, mut recv, _lease, lease_revoked: _, .. } = stream;
    let up = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut tokio::io::stdin(), &mut send).await;
        let _ = send.finish();
    });
    let mut stdout = tokio::io::stdout();
    let down = tokio::io::copy(&mut recv, &mut stdout).await;
    up.abort();
    let refused = dial::closed_error(&conn);
    conn.close(0u32.into(), b"");
    drop(_lease);
    endpoint.close().await;
    match (refused, down) {
        (Some(err), _) => Err(err),
        (None, Ok(_)) => Ok(()),
        (None, Err(err)) => Err(DialError::Unreachable(format!("connection lost: {err}"))),
    }
}

fn read_input_bytes(path: Option<&str>) -> Result<Vec<u8>> {
    match path {
        Some(p) => std::fs::read(p).with_context(|| format!("reading {p}")),
        None => {
            let mut buf = Vec::new();
            std::io::stdin().read_to_end(&mut buf).context("reading stdin")?;
            Ok(buf)
        }
    }
}

async fn swarm_cmd(args: &Args) -> Result<ExitCode> {
    let state = args.state()?;
    match args.pos(1, "swarm subcommand")? {
        "init" => {
            let label = args.get("label").map(str::to_string).unwrap_or_else(hostname);
            let serves = args.has("--serves");
            let url = state.relay()?.ok_or_else(|| anyhow!("relay must be configured before swarm init"))?;
            let ca = state.relay_ca()?.ok_or_else(|| anyhow!("relay-ca.der is missing"))?;
            let key = state.node_key()?;
            let verified = swarm::create_genesis(&key, &label, serves, RelayInfo::from_der(url, &ca), vec![])?;
            let bytes = swarm::serialize_log(&verified.entries)?;
            if let Some(out) = args.get("out") {
                cterm_net::state::write_private(std::path::Path::new(out), &bytes)
                    .with_context(|| format!("writing {out}"))?;
            } else {
                use std::io::Write;
                std::io::stdout().write_all(&bytes)?;
            }
        }
        "verify" => {
            let bytes = read_input_bytes(args.get("in"))?;
            let verified = swarm::verify_log(&bytes, None)?;
            println!(
                "{}",
                serde_json::json!({
                    "swarm_id": verified.swarm_id.to_string(),
                    "epoch": verified.epoch,
                    "tip_hash": verified.tip_hash_hex(),
                    "members": verified.members.len(),
                })
            );
        }
        "install-log" => {
            let bytes = read_input_bytes(args.get("in"))?;
            let expect_self = args
                .get("expect-self")
                .map(|s| s.parse::<EndpointId>().context("--expect-self"))
                .transpose()?;
            let verified = swarm::install_verified_log_expecting(&state, &bytes, expect_self)?;
            println!("{}", swarm::status_json(&state, &verified, false)?);
        }
        "status" => {
            let Some(local) = swarm::load_state_swarm(&state)? else {
                println!("{}", serde_json::json!({"enabled": false}));
                return Ok(ExitCode::SUCCESS);
            };
            let refresh = args.has("--refresh");
            let strict = args.has("--strict");
            let timeout = Duration::from_millis(
                args.get("timeout").map_or(Ok(3000), str::parse).context("--timeout")?,
            );
            let (verified, stale, relay_version) = if refresh {
                let client = ControlClient::from_swarm(&state, &local)?;
                match client.pull_with_relay_version(&state, timeout).await {
                    Ok((v, rv)) => (v, false, Some(rv.unwrap_or_default())),
                    Err(ControlError::Revoked(msg)) => {
                        eprintln!("cterm-net: revoked from swarm: {msg}");
                        return Ok(ExitCode::from(2));
                    }
                    Err(err) => {
                        if strict {
                            eprintln!("cterm-net: relay refresh failed: {err}");
                            return Ok(ExitCode::from(3));
                        }
                        (local, true, None)
                    }
                }
            } else {
                (local, false, None)
            };
            let self_id = state.node_key()?.public();
            if !verified.is_member(&self_id) {
                eprintln!("cterm-net: this device has been revoked from the swarm");
                return Ok(ExitCode::from(2));
            }
            println!(
                "{}",
                swarm::status_json_with_relay_version(&state, &verified, stale, relay_version.as_deref())?
            );
        }
        "add-linux" => {
            let id: EndpointId = args
                .get("id")
                .ok_or_else(|| anyhow!("--id is required"))?
                .parse()
                .context("--id")?;
            let label = args.get("label").ok_or_else(|| anyhow!("--label is required"))?.to_string();
            let key = state.node_key()?;
            let client = ControlClient::from_state(&state)?;
            let rec = MemberRecord { id, label, role: Role::Member, serves: true, color: None };
            match client
                .commit_with_rebase(&state, Duration::from_secs(10), |cur| {
                    swarm::propose_add_member(cur, &key, rec.clone())
                })
                .await
            {
                Ok(v) => println!("{}", swarm::status_json(&state, &v, false)?),
                Err(ControlError::Revoked(msg)) => {
                    eprintln!("cterm-net: {msg}");
                    return Ok(ExitCode::from(2));
                }
                Err(err) => bail!("{err}"),
            }
        }
        "kick" => {
            let target: EndpointId = args.pos(2, "member id")?.parse().context("member id")?;
            let key = state.node_key()?;
            let client = ControlClient::from_state(&state)?;
            match client
                .commit_with_rebase(&state, Duration::from_secs(10), |cur| {
                    swarm::propose_kick(cur, &key, target)
                })
                .await
            {
                Ok(v) => println!("{}", swarm::status_json(&state, &v, false)?),
                Err(ControlError::Revoked(msg)) => {
                    eprintln!("cterm-net: {msg}");
                    return Ok(ExitCode::from(2));
                }
                Err(err) => bail!("{err}"),
            }
        }
        "leave" => {
            swarm::leave(&state, args.has("--forget-only")).await?;
        }
        "set-serves" => {
            let serves: bool = args.pos(2, "true|false")?.parse().context("true|false")?;
            let key = state.node_key()?;
            let self_id = key.public();
            let client = ControlClient::from_state(&state)?;
            match client
                .commit_with_rebase(&state, Duration::from_secs(10), |cur| {
                    swarm::propose_set_serves(cur, &key, self_id, serves)
                })
                .await
            {
                Ok(v) => println!("{}", swarm::status_json(&state, &v, false)?),
                Err(ControlError::Revoked(msg)) => {
                    eprintln!("cterm-net: {msg}");
                    return Ok(ExitCode::from(2));
                }
                Err(err) => bail!("{err}"),
            }
        }
        "set-color" => {
            let target: EndpointId = args.pos(2, "member id")?.parse().context("member id")?;
            let raw = args.pos(3, "0..15|auto")?;
            let color = if raw.eq_ignore_ascii_case("auto")
                || raw.eq_ignore_ascii_case("default")
                || raw.eq_ignore_ascii_case("none")
            {
                None
            } else {
                let n: u8 = raw.parse().context("0..15|auto")?;
                if n >= swarm::SERVER_COLOR_COUNT {
                    bail!("color must be in 0..{} or 'auto'", swarm::SERVER_COLOR_COUNT);
                }
                Some(n)
            };
            let key = state.node_key()?;
            let client = ControlClient::from_state(&state)?;
            match client
                .commit_with_rebase(&state, Duration::from_secs(10), |cur| {
                    swarm::propose_set_color(cur, &key, target, color)
                })
                .await
            {
                Ok(v) => println!("{}", swarm::status_json(&state, &v, false)?),
                Err(ControlError::Revoked(msg)) => {
                    eprintln!("cterm-net: {msg}");
                    return Ok(ExitCode::from(2));
                }
                Err(err) => bail!("{err}"),
            }
        }
        "set-label" => {
            let raw_target = args.pos(2, "member id|self")?;
            let label = args.pos(3, "label")?;
            let key = state.node_key()?;
            let target = if raw_target.eq_ignore_ascii_case("self") {
                key.public()
            } else {
                raw_target.parse().context("member id")?
            };
            let client = ControlClient::from_state(&state)?;
            match client
                .commit_with_rebase(&state, Duration::from_secs(10), |cur| {
                    swarm::propose_set_label(cur, &key, target, label)
                })
                .await
            {
                Ok(v) => println!("{}", swarm::status_json(&state, &v, false)?),
                Err(ControlError::Revoked(msg)) => {
                    eprintln!("cterm-net: {msg}");
                    return Ok(ExitCode::from(2));
                }
                Err(err) => bail!("{err}"),
            }
        }
        "watch" => {
            let Some(initial) = swarm::load_state_swarm(&state)? else {
                bail!("swarm mode is not enabled");
            };
            println!("{}", swarm::status_json(&state, &initial, false)?);
            let _ = std::io::stdout().flush();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<LeaseEvent>();
            let _handle = spawn_lease_watcher(
                state.clone(),
                LeaseConfig::default(),
                None,
                None,
                move |ev| {
                    let _ = tx.send(ev);
                },
            );
            let mut emit_on_recovery = true;
            while let Some(ev) = rx.recv().await {
                match ev {
                    LeaseEvent::Updated(v) => {
                        emit_on_recovery = false;
                        println!("{}", swarm::status_json(&state, &v, false)?);
                        let _ = std::io::stdout().flush();
                    }
                    LeaseEvent::Reconnected => {}
                    LeaseEvent::LeaseValid => {
                        if emit_on_recovery {
                            emit_on_recovery = false;
                            if let Some(v) = swarm::load_state_swarm(&state)? {
                                println!("{}", swarm::status_json(&state, &v, false)?);
                                let _ = std::io::stdout().flush();
                            }
                        }
                    }
                    LeaseEvent::Revoked(RevokeReason::SelfRevoked) => {
                        eprintln!("cterm-net: revoked from swarm");
                        return Ok(ExitCode::from(2));
                    }
                    LeaseEvent::Revoked(RevokeReason::LeaseExpired(_)) => {
                        emit_on_recovery = true;
                    }
                    LeaseEvent::Revoked(RevokeReason::PeerRevoked(_)) => {}
                }
            }
        }
        other => bail!("unknown swarm subcommand {other:?}\n{USAGE}"),
    }
    Ok(ExitCode::SUCCESS)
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
            eprintln!(
                "cterm-net relay: https {:?}, quic {:?}, control {}",
                server.https_addr(),
                server.quic_addr(),
                server.control_addr()
            );
            server.join().await?;
        }
        "ca" => println!("{}", data_encoding::BASE64URL_NOPAD.encode(&relay::root(&dir, ip()?)?)),
        "init-swarm" => {
            let bytes = read_input_bytes(args.get("in"))?;
            let verified = relay::init_swarm(&dir, &bytes)?;
            println!(
                "{}",
                serde_json::json!({
                    "swarm_id": verified.swarm_id.to_string(),
                    "epoch": verified.epoch,
                    "tip_hash": verified.tip_hash_hex(),
                })
            );
        }
        other => bail!("unknown relay command {other:?}\n{USAGE}"),
    }
    Ok(ExitCode::SUCCESS)
}

#[cfg(not(feature = "relay"))]
async fn relay(_args: &Args) -> Result<ExitCode> {
    bail!("this cterm-net was built without the relay")
}
