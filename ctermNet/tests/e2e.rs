//! Relay, host and devices in one process on loopback: who gets through, who is refused, pairing.

use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use cterm_net::{
    dial::{self, DialError},
    endpoint::{self, Relay},
    pair::{self, PairingCode},
    relay,
    serve::Host,
    state::StateDir,
};
use iroh::{EndpointId, RelayUrl, Watcher};

struct World {
    dir: tempfile::TempDir,
    relay_dir: PathBuf,
    relay_url: RelayUrl,
    relay_ca: Vec<u8>,
    _relay: iroh_relay::server::Server,
}

impl World {
    async fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip = "127.0.0.1".parse().unwrap();
        let server = relay::spawn(ip, &relay_dir, free_port()).await.unwrap();
        let relay_url = format!("https://127.0.0.1:{}", server.https_addr().unwrap().port()).parse().unwrap();
        let relay_ca = relay::root(&relay_dir, ip).unwrap();
        Self { dir, relay_dir, relay_url, relay_ca, _relay: server }
    }

    /// A machine's state directory; with `on_relay`, it uses the relay and the relay lets it in.
    fn machine(&self, name: &str, on_relay: bool) -> Arc<StateDir> {
        let state = StateDir::open(self.dir.path().join(name)).unwrap();
        state.set_relay(&self.relay_url, &self.relay_ca).unwrap();
        if on_relay {
            relay::allow(&self.relay_dir, &id(&state), name).unwrap();
        }
        Arc::new(state)
    }

    /// Starts a host whose "mux" echoes its input and leaves a marker file when started.
    async fn host(&self, state: Arc<StateDir>) -> PathBuf {
        let marker = self.dir.path().join(format!("mux-started-{}", id(&state)));
        let script = self.dir.path().join(format!("fake-mux-{}", id(&state)));
        std::fs::write(&script, format!("#!/bin/sh\ntouch '{}'\nexec cat\n", marker.display())).unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let host = Host::bind(state.clone()).await.unwrap();
        tokio::spawn(host.run(script));
        wait_for(&state.path("serve-addrs")).await;
        marker
    }
}

/// A loopback address whose port is free for both TCP and UDP, as the relay needs.
fn free_port() -> std::net::SocketAddr {
    loop {
        let tcp = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = tcp.local_addr().unwrap();
        if std::net::UdpSocket::bind(addr).is_ok() {
            return addr;
        }
    }
}

fn id(state: &StateDir) -> EndpointId {
    state.node_key().unwrap().public()
}

async fn wait_for(path: &Path) {
    for _ in 0..100 {
        if path.exists() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("{} never appeared", path.display());
}

#[tokio::test(flavor = "multi_thread")]
async fn paired_device_reaches_the_mux() {
    let world = World::new().await;
    let host = world.machine("host", true);
    let laptop = world.machine("laptop", true);
    host.authorize(&id(&laptop), "laptop").unwrap();
    world.host(host.clone()).await;

    let mut stream = dial::connect(laptop, id(&host), &[], Duration::from_secs(20)).await.unwrap();
    stream.send.write_all(b"hello mux").await.unwrap();
    let mut echoed = [0u8; 9];
    tokio::time::timeout(Duration::from_secs(10), stream.recv.read_exact(&mut echoed)).await.unwrap().unwrap();
    assert_eq!(&echoed, b"hello mux");
}

#[tokio::test(flavor = "multi_thread")]
async fn relay_refuses_an_unlisted_device() {
    let world = World::new().await;
    let stranger = world.machine("stranger", false);
    let endpoint = endpoint::bind(&stranger, &[], Relay::Configured).await.unwrap();
    let mut denied = None;
    for _ in 0..100 {
        denied = endpoint.home_relay_status().get().iter().find_map(|s| s.auth_denied_reason().map(str::to_string));
        if denied.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(denied.as_deref(), Some("not allowed"));
}

#[tokio::test(flavor = "multi_thread")]
async fn host_refuses_an_unpaired_device_before_starting_the_mux() {
    let world = World::new().await;
    let host = world.machine("host", true);
    let intruder = world.machine("intruder", true); // let in by the relay, unknown to the host
    let marker = world.host(host.clone()).await;

    let refusal = match dial::connect(intruder, id(&host), &[], Duration::from_secs(20)).await {
        Err(err) => err,
        Ok(mut stream) => {
            let _ = stream.send.write_all(b"x").await;
            let mut buf = [0u8; 1];
            let _ = tokio::time::timeout(Duration::from_secs(10), stream.recv.read(&mut buf)).await;
            dial::closed_error(&stream.conn).expect("host closed the connection with a reason")
        }
    };
    assert!(matches!(refusal, DialError::Denied(_)), "{refusal:?}");
    assert!(!marker.exists(), "the mux must not start for an unpaired device");
}

#[tokio::test(flavor = "multi_thread")]
async fn pairing_code_works_once() {
    let world = World::new().await;
    let host = world.machine("host", true);
    world.host(host.clone()).await;
    let phone = Arc::new(StateDir::open(world.dir.path().join("phone")).unwrap()); // no relay yet

    let code = pair::offer(&host, "home", pair::OFFER_TTL).unwrap();
    let mut code = PairingCode::decode(&code.encode()).unwrap();
    // Loopback: macOS's application firewall would hold inbound LAN packets to a fresh test binary.
    code.addrs = vec![([127, 0, 0, 1], code.addrs[0].port()).into()];
    let waiting = {
        let host = host.clone();
        tokio::spawn(async move { pair::wait_offer(&host).await.unwrap() })
    };
    assert!(pair::pair(phone.clone(), &code, "phone").await.unwrap());
    assert_eq!(waiting.await.unwrap(), Some((id(&phone), "phone".to_string())));
    assert!(host.is_authorized(&id(&phone)).unwrap());
    assert_eq!(phone.relay().unwrap(), Some(world.relay_url.clone()), "device adopts the host's relay");

    // The same code again: the offer is used up.
    let other = Arc::new(StateDir::open(world.dir.path().join("other")).unwrap());
    assert!(!pair::pair(other.clone(), &code, "other").await.unwrap());
    assert!(!host.is_authorized(&id(&other)).unwrap());

    // An expired offer.
    let mut expired = pair::offer(&host, "home", Duration::ZERO).unwrap();
    expired.addrs = code.addrs.clone();
    assert!(!pair::pair(other.clone(), &expired, "other").await.unwrap());
    assert!(!host.is_authorized(&id(&other)).unwrap());
}
