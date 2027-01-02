//! Relay, host and devices in one process on loopback: legacy compatibility, swarm mesh,
//! relay-ordered admission, active-session lease teardown, concurrent commits, and cutover safety.

use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use cterm_net::{
    control::{ControlClient, LeaseConfig},
    dial::{self, DialError},
    endpoint::{self, MUX_ALPN, Relay},
    pair::{self, PairingCode},
    relay::{self, RelayHandle},
    serve::Host,
    state::StateDir,
    swarm::{self, MemberRecord, RelayInfo, Role},
};
use iroh::{EndpointAddr, EndpointId, RelayUrl, Watcher};

struct World {
    dir: tempfile::TempDir,
    relay_dir: PathBuf,
    relay_url: RelayUrl,
    relay_ca: Vec<u8>,
    relay: Option<RelayHandle>,
    relay_listen: std::net::SocketAddr,
}

impl World {
    async fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let relay_dir = dir.path().join("relay");
        let ip = "127.0.0.1".parse().unwrap();
        let (listen, server) = loop {
            let listen = free_port_pair();
            if let Ok(server) = relay::spawn(ip, &relay_dir, listen).await {
                break (listen, server);
            }
        };
        let relay_url = format!("https://127.0.0.1:{}", server.https_addr().unwrap().port())
            .parse()
            .unwrap();
        let relay_ca = relay::root(&relay_dir, ip).unwrap();
        Self { dir, relay_dir, relay_url, relay_ca, relay: Some(server), relay_listen: listen }
    }

    fn stop_relay(&mut self) {
        self.relay = None;
    }

    async fn restart_relay(&mut self) {
        self.relay = None;
        let ip = "127.0.0.1".parse().unwrap();
        for _ in 0..30 {
            tokio::time::sleep(Duration::from_millis(50)).await;
            if let Ok(server) = relay::spawn(ip, &self.relay_dir, self.relay_listen).await {
                self.relay = Some(server);
                return;
            }
        }
        panic!("relay failed to rebind {}", self.relay_listen);
    }

    /// A machine's state directory configured with this world's relay.
    fn machine(&self, name: &str, _unused: bool) -> Arc<StateDir> {
        let state = StateDir::open(self.dir.path().join(name)).unwrap();
        state.set_relay(&self.relay_url, &self.relay_ca).unwrap();
        Arc::new(state)
    }

    /// Initializes a swarm with `founder` as epoch-1 Admin and activates it on the relay.
    fn init_swarm(&self, founder: &StateDir, label: &str, extra: Vec<MemberRecord>) {
        let key = founder.node_key().unwrap();
        let genesis = swarm::create_genesis(
            &key,
            label,
            true,
            RelayInfo::from_der(self.relay_url.clone(), &self.relay_ca),
            extra,
        )
        .unwrap();
        let bytes = swarm::serialize_log(&genesis.entries).unwrap();
        swarm::install_verified_log(founder, &bytes).unwrap();
        relay::init_swarm(&self.relay_dir, &bytes).unwrap();
    }

    /// Starts a host whose "mux" echoes its input and leaves a marker file when started.
    async fn host(&self, state: Arc<StateDir>) -> PathBuf {
        self.host_with_lease(state, LeaseConfig::default()).await
    }

    async fn host_with_lease(&self, state: Arc<StateDir>, lease: LeaseConfig) -> PathBuf {
        let marker = self.dir.path().join(format!("mux-started-{}", id(&state)));
        let script = self.dir.path().join(format!("fake-mux-{}", id(&state)));
        std::fs::write(&script, format!("#!/bin/sh\ntouch '{}'\nexec cat\n", marker.display()))
            .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let host = Host::bind_with_lease_config(state.clone(), lease).await.unwrap();
        assert!(
            !host.endpoint().bound_sockets().is_empty(),
            "production Host must bind IP transports for direct hole-punching"
        );
        tokio::spawn(host.run(script));
        wait_for(&state.path("serve-ready")).await;
        marker
    }

    async fn host_with_direct_and_lease(
        &self,
        state: Arc<StateDir>,
        lease: LeaseConfig,
    ) -> (PathBuf, std::net::SocketAddr) {
        let marker = self.dir.path().join(format!("mux-started-{}", id(&state)));
        let script = self.dir.path().join(format!("fake-mux-{}", id(&state)));
        std::fs::write(&script, format!("#!/bin/sh\ntouch '{}'\nexec cat\n", marker.display()))
            .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();
        let host = Host::bind_with_relay_and_lease(state.clone(), Relay::Configured, lease)
            .await
            .unwrap();
        let port = host
            .endpoint()
            .bound_sockets()
            .first()
            .expect("Relay::Configured must bind an IP socket")
            .port();
        tokio::spawn(host.run(script));
        wait_for(&state.path("serve-ready")).await;
        (marker, ([127, 0, 0, 1], port).into())
    }
}

/// A loopback address whose port `p` is free for TCP+UDP and `p+1` is free for TCP control.
fn free_port_pair() -> std::net::SocketAddr {
    loop {
        let tcp = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = tcp.local_addr().unwrap();
        let Some(ctrl_port) = addr.port().checked_add(1) else {
            continue;
        };
        let ctrl_addr = std::net::SocketAddr::new(addr.ip(), ctrl_port);
        if std::net::UdpSocket::bind(addr).is_ok()
            && std::net::TcpListener::bind(ctrl_addr).is_ok()
        {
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

async fn approve_join(host: Arc<StateDir>, code: &PairingCode, joiner: Arc<StateDir>, label: &str, serves: bool) {
    let secret = code.secret.clone();
    let host_wait = host.clone();
    let wait_task = tokio::spawn(async move {
        let h2 = host_wait.clone();
        let s2 = secret.clone();
        pair::wait_offer(&host_wait, &secret, move |remote, _lbl, _serves| {
            pair::decide_offer(&h2, &s2, remote, true).unwrap();
        })
        .await
        .unwrap()
    });
    let joined = pair::join(joiner.clone(), code, label, serves, Some(code.id)).await.unwrap();
    assert!(joined.is_some(), "expected approved join to succeed");
    assert_eq!(wait_task.await.unwrap(), Some((id(&joiner), label.to_string())));
}

#[tokio::test(flavor = "multi_thread")]
async fn relay_refuses_an_unlisted_device() {
    let world = World::new().await;
    let stranger = world.machine("stranger", false);
    let endpoint = endpoint::bind(&stranger, &[], Relay::Configured).await.unwrap();
    let mut denied = None;
    for _ in 0..100 {
        denied = endpoint
            .home_relay_status()
            .get()
            .iter()
            .find_map(|s| s.auth_denied_reason().map(str::to_string));
        if denied.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(denied.as_deref(), Some("not allowed"));
}

#[tokio::test(flavor = "multi_thread")]
async fn relay_kick_disconnects_duplicate_transports() {
    use iroh_relay::{
        client::ClientBuilder,
        protos::relay::{ClientToRelayMsg, RelayToClientMsg},
    };
    use n0_future::{SinkExt, StreamExt};

    let world = World::new().await;
    let founder = world.machine("founder", false);
    let member = world.machine("member", false);
    let member_id = id(&member);
    world.init_swarm(&founder, "founder", vec![MemberRecord {
        id: member_id,
        label: "member".into(),
        role: Role::Member,
        serves: false,
        color: None,
    }]);

    let mut roots = rustls::RootCertStore::empty();
    roots.add(rustls_pki_types::CertificateDer::from(world.relay_ca.clone())).unwrap();
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let tls = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(roots)
        .with_no_client_auth();
    let builder = ClientBuilder::new(
        world.relay_url.clone(),
        member.node_key().unwrap(),
        iroh::dns::DnsResolver::new(),
    )
    .tls_client_config(tls);
    let timeout = Duration::from_secs(5);

    // Use raw relay connections (no QUIC, reconnection, or control-plane lease to
    // obscure whether the already-admitted transport itself was closed).
    let mut clients = Vec::new();
    for token in [*b"firstcon", *b"secondcn"] {
        let client = tokio::time::timeout(timeout, async {
            let mut client = builder.connect().await.unwrap();
            client.send(ClientToRelayMsg::Ping(token)).await.unwrap();
            loop {
                let frame = client.next().await.expect("relay transport closed before pong").unwrap();
                if frame == RelayToClientMsg::Pong(token) {
                    break client;
                }
            }
        })
        .await
        .expect("relay transport was never registered");
        clients.push(client);
    }

    let key = founder.node_key().unwrap();
    ControlClient::from_state(&founder).unwrap()
        .commit_with_rebase(&founder, timeout, |swarm| swarm::propose_kick(swarm, &key, member_id))
        .await
        .unwrap();

    tokio::time::timeout(timeout, async {
        for client in &mut clients {
            while let Some(Ok(_)) = client.next().await {}
        }
    })
    .await
    .expect("kick left an admitted relay transport open");
}

// ---------------------------------------------------------------------------
// Swarm Acceptance Tests
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn swarm_join_v2_and_mutual_mesh() {
    let world = World::new().await;
    let mac1 = world.machine("mac1", false);
    world.init_swarm(&mac1, "mac1", vec![]);

    // Join mac2 BEFORE mac1 starts serving: relay-only join requires no serve process or inbound port.
    let mac2 = Arc::new(StateDir::open(world.dir.path().join("mac2")).unwrap()); // no relay yet
    let code = PairingCode::decode(
        &pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap().encode(),
    )
    .unwrap();
    approve_join(mac1.clone(), &code, mac2.clone(), "mac2", true).await;
    assert_eq!(mac2.relay().unwrap(), Some(world.relay_url.clone()));
    assert!(swarm::load_state_swarm(&mac2).unwrap().is_some());

    // Standalone endpoint binds IP transports for direct hole-punching.
    let standalone_ep = endpoint::bind(&mac2, &[], Relay::Configured).await.unwrap();
    assert!(!standalone_ep.bound_sockets().is_empty());
    standalone_ep.close().await;

    // Bind mac1's production Host; dial mac2 -> mac1 with standalone dial::connect.
    let marker1 = world.dir.path().join(format!("mux-started-{}", id(&mac1)));
    let script1 = world.dir.path().join(format!("fake-mux-{}", id(&mac1)));
    std::fs::write(&script1, format!("#!/bin/sh\ntouch '{}'\nexec cat\n", marker1.display())).unwrap();
    std::fs::set_permissions(&script1, std::fs::Permissions::from_mode(0o700)).unwrap();
    let host1 = Host::bind(mac1.clone()).await.unwrap();
    assert!(!host1.endpoint().bound_sockets().is_empty());
    let ep1 = host1.endpoint().clone();
    tokio::spawn(host1.run(script1));
    wait_for(&mac1.path("serve-ready")).await;

    let mut s1 = dial::connect(mac2.clone(), id(&mac1), &[], Duration::from_secs(20)).await.unwrap();
    s1.send.write_all(b"ping1").await.unwrap();
    let mut buf = [0u8; 5];
    tokio::time::timeout(Duration::from_secs(10), s1.recv.read_exact(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buf, b"ping1");
    // Connection should upgrade to a direct IP path via QAD / hole-punching.
    let upgraded_direct = tokio::time::timeout(Duration::from_secs(10), async {
        use n0_future::StreamExt;
        let mut paths = s1.conn.paths_stream();
        while let Some(list) = paths.next().await {
            if list.iter().any(|p| p.is_selected() && p.is_ip()) {
                return true;
            }
        }
        false
    })
    .await
    .unwrap_or(false);
    assert!(upgraded_direct, "expected connection to upgrade to a direct IP path");
    drop(s1);

    // mac2 also starts serving; verify mutual mesh (mac1 -> mac2 sharing host1's relay endpoint).
    world.host(mac2.clone()).await;

    let mut s2 = dial::connect_on_endpoint(
        ep1,
        mac1.clone(),
        id(&mac2),
        &[],
        Duration::from_secs(20),
        LeaseConfig::default(),
        None,
    )
    .await
    .unwrap();
    s2.send.write_all(b"ping2").await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), s2.recv.read_exact(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buf, b"ping2");

    // Explicit --port binds the requested UDP port.
    let pinned_port = {
        let sock = std::net::UdpSocket::bind("0.0.0.0:0").unwrap();
        sock.local_addr().unwrap().port()
    };
    let pinned_state = world.machine("pinned", false);
    let pinned_host = Host::bind_with_port(pinned_state, Some(pinned_port)).await.unwrap();
    assert!(
        pinned_host.endpoint().bound_sockets().iter().any(|a| a.port() == pinned_port),
        "expected Host::bind_with_port(Some({pinned_port})) to bind UDP port {pinned_port}, got {:?}",
        pinned_host.endpoint().bound_sockets()
    );
    drop(pinned_host);

    // Reusing the same v=2 code fails because the offer was consumed.
    let other = Arc::new(StateDir::open(world.dir.path().join("other")).unwrap());
    assert!(pair::join(other.clone(), &code, "other", false, None).await.unwrap().is_none());

    // Mismatched --expect-id fails immediately before dialing.
    let wrong_expected = iroh::SecretKey::generate().public();
    assert!(pair::join(other.clone(), &code, "other", false, Some(wrong_expected)).await.is_err());

    // Expired offer fails.
    let expired = pair::offer(&mac1, "mac1", Duration::ZERO).await.unwrap();
    assert!(pair::join(other, &expired, "other", false, None).await.unwrap().is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_inflight_kick_and_independent_lease_teardown() {
    let mut world = World::new().await;
    let mac1 = world.machine("mac1", false);
    let mac2 = world.machine("mac2", false);
    let mac3 = world.machine("mac3", false);

    // Start with mac1, mac2, mac3 all in genesis.
    let key1 = mac1.node_key().unwrap();
    let genesis = swarm::create_genesis(
        &key1,
        "mac1",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![
            MemberRecord { id: id(&mac2), label: "mac2".into(), role: Role::Admin, serves: true, color: None },
            MemberRecord { id: id(&mac3), label: "mac3".into(), role: Role::Admin, serves: true, color: None },
        ],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&mac1, &gbytes).unwrap();
    swarm::install_verified_log(&mac2, &gbytes).unwrap();
    swarm::install_verified_log(&mac3, &gbytes).unwrap();
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    let short_lease = LeaseConfig {
        ttl: Duration::from_millis(1200),
        heartbeat: Duration::from_millis(300),
    };
    let marker = world.host_with_lease(mac1.clone(), short_lease).await;

    // 1. Delayed bi-stream open after QUIC handshake while mac2 is kicked on the relay:
    //    `serve_mux` runs its relay-ordered admission point after `accept_bi()` and must deny
    //    before spawning `cterm-mux`.
    let ep2 = endpoint::bind(&mac2, &[], Relay::Configured).await.unwrap();
    let addr1 = EndpointAddr::new(id(&mac1)).with_relay_url(world.relay_url.clone());
    let conn2 = ep2.connect(addr1, MUX_ALPN).await.unwrap();

    // Commit kick of mac2 on the relay BEFORE mac2 opens the bi-stream.
    let client1 = ControlClient::from_state(&mac1).unwrap();
    client1
        .commit_with_rebase(&mac1, Duration::from_secs(5), |cur| {
            swarm::propose_kick(cur, &key1, id(&mac2))
        })
        .await
        .unwrap();

    // Now mac2 attempts to open the bi-stream; mac1 must close it and NEVER start mux.
    if let Ok((mut s, mut r)) = conn2.open_bi().await {
        let _ = s.write_all(b"hi").await;
        let mut b = [0u8; 4];
        let _ = tokio::time::timeout(Duration::from_secs(5), r.read(&mut b)).await;
    }
    assert!(!marker.exists(), "mux must not spawn for kicked peer after delayed open_bi");
    ep2.close().await;

    // 2. Active session (mac3 -> mac1) tears down deterministically on independent lease expiry
    //    when relay stops, then recovers once relay restarts.
    let mut active = dial::connect_with_lease_config(
        mac3.clone(),
        id(&mac1),
        &[],
        Duration::from_secs(10),
        short_lease,
    )
    .await
    .unwrap();
    active.send.write_all(b"ok").await.unwrap();
    let mut b2 = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(5), active.recv.read_exact(&mut b2))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&b2, b"ok");

    // Kill the relay -> independent monotonic lease deadline (1.2s) must close active session.
    world.stop_relay();
    let closed_in = tokio::time::timeout(Duration::from_secs(4), active.conn.closed()).await;
    assert!(closed_in.is_ok(), "active session must close when relay lease expires");
    drop(active);

    // Restart relay -> serve's watcher reconnects and restores LeaseValid, then accepts mac3.
    world.restart_relay().await;
    let mut recovered = None;
    for _ in 0..30 {
        if let Ok(mut stream) = dial::connect_with_lease_config(
            mac3.clone(),
            id(&mac1),
            &[],
            Duration::from_secs(5),
            short_lease,
        )
        .await
        {
            if stream.send.write_all(b"up").await.is_ok()
                && tokio::time::timeout(Duration::from_secs(2), stream.recv.read_exact(&mut b2))
                    .await
                    .is_ok_and(|r| r.is_ok())
            {
                assert_eq!(&b2, b"up");
                recovered = Some(stream);
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let recovered = recovered.expect("serve must recover and accept sessions after relay restart");

    // 3. Push-based active-session teardown: kicking mac3 while connected closes immediately.
    client1
        .commit_with_rebase(&mac1, Duration::from_secs(5), |cur| {
            swarm::propose_kick(cur, &key1, id(&mac3))
        })
        .await
        .unwrap();
    let push_closed = tokio::time::timeout(Duration::from_secs(3), recovered.conn.closed()).await;
    assert!(push_closed.is_ok(), "active session must close promptly when peer is kicked");

    // 4. Outbound dial denial: an active member dialing a kicked (and offline) peer fails closed with Denied.
    let outbound = dial::connect(mac1.clone(), id(&mac3), &[], Duration::from_secs(5)).await;
    assert!(
        matches!(outbound, Err(DialError::Denied(_))),
        "outbound dial to kicked offline peer must fail with DialError::Denied"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_concurrent_commit_409_rebase_and_kick_abort() {
    let world = World::new().await;
    let admin1 = world.machine("admin1", false);
    let admin2 = world.machine("admin2", false);
    let linux = world.machine("linux", false);
    let key1 = admin1.node_key().unwrap();
    let key2 = admin2.node_key().unwrap();

    let genesis = swarm::create_genesis(
        &key1,
        "admin1",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![MemberRecord { id: id(&admin2), label: "admin2".into(), role: Role::Admin, serves: false, color: None }],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&admin1, &gbytes).unwrap();
    swarm::install_verified_log(&admin2, &gbytes).unwrap();
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    // Both admins race at epoch 1 -> 2: admin1 adds linux, admin2 updates its serves flag.
    let c1 = ControlClient::from_state(&admin1).unwrap();
    let c2 = ControlClient::from_state(&admin2).unwrap();
    let a1 = admin1.clone();
    let a2 = admin2.clone();
    let linux_id = id(&linux);
    let admin2_id = id(&admin2);

    let (r1, r2) = tokio::join!(
        c1.commit_with_rebase(&a1, Duration::from_secs(5), move |cur| {
            swarm::propose_add_member(
                cur,
                &key1,
                MemberRecord { id: linux_id, label: "linux".into(), role: Role::Member, serves: true, color: None },
            )
        }),
        c2.commit_with_rebase(&a2, Duration::from_secs(5), move |cur| {
            swarm::propose_set_serves(cur, &key2, admin2_id, true)
        })
    );
    let v1 = r1.unwrap();
    let v2 = r2.unwrap();
    assert!(v1.epoch >= 2 && v2.epoch >= 2);
    let latest = c1.pull(&admin1, Duration::from_secs(5)).await.unwrap();
    assert_eq!(latest.epoch, 3);
    assert!(latest.is_member(&linux_id));
    assert!(latest.members[&admin2_id].serves);

    // Now admin1 kicks admin2; admin2's subsequent commit must abort (revoked).
    let key1_b = admin1.node_key().unwrap();
    let key2_b = admin2.node_key().unwrap();
    c1.commit_with_rebase(&admin1, Duration::from_secs(5), move |cur| {
        swarm::propose_kick(cur, &key1_b, admin2_id)
    })
    .await
    .unwrap();
    let kicked_res = c2
        .commit_with_rebase(&admin2, Duration::from_secs(5), move |cur| {
            swarm::propose_set_serves(cur, &key2_b, admin2_id, false)
        })
        .await;
    assert!(kicked_res.is_err(), "kicked admin must not be able to commit");
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_offer_burn_cancel_recovery_and_already_enabled_reject() {
    let mut world = World::new().await;
    let mac1 = world.machine("mac1", false);
    world.init_swarm(&mac1, "mac1", vec![]);

    // 1. Rejecting a pending joiner immediately burns pairing.json and cancels on relay.
    let rejectee = Arc::new(StateDir::open(world.dir.path().join("rejectee")).unwrap());
    let code1 = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    let secret1 = code1.secret.clone();
    let h1 = mac1.clone();
    let w1 = tokio::spawn(async move {
        let h2 = h1.clone();
        let s2 = secret1.clone();
        pair::wait_offer(&h1, &secret1, move |remote, _, _| {
            pair::decide_offer(&h2, &s2, remote, false).unwrap();
        })
        .await
        .unwrap()
    });
    assert!(pair::join(rejectee.clone(), &code1, "rejectee", false, None).await.unwrap().is_none());
    assert!(w1.await.unwrap().is_none());
    assert!(!mac1.path("pairing.json").exists(), "rejected offer must burn pairing.json");

    // 2. offer-cancel invalidates server-side offer immediately.
    let code2 = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    pair::cancel_offer(&mac1).await.unwrap();
    assert!(pair::join(rejectee.clone(), &code2, "rejectee", false, None).await.unwrap().is_none());

    // 3a. Outage recovery: fenced commit lands on relay, then relay restarts (clearing OfferTable)
    //     BEFORE joiner fetches the log. Joiner's pair::join recovers via fetch_full_log without
    //     a second admission or duplicate epoch.
    let joiner = Arc::new(StateDir::open(world.dir.path().join("joiner")).unwrap());
    let code3 = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    let joiner_client =
        ControlClient::new(&world.relay_url, &world.relay_ca, joiner.node_key().unwrap()).unwrap();
    assert_eq!(
        joiner_client
            .submit_join_request(code3.id, &code3.secret, "joiner", false, Duration::from_secs(5))
            .await
            .unwrap(),
        cterm_net::control::JoinSubmitStatus::Pending
    );

    // Run a FENCED commit on the relay, then restart relay deterministically before joiner fetches.
    let key1 = mac1.node_key().unwrap();
    let client1 = ControlClient::from_state(&mac1).unwrap();
    let secret3_hash = blake3::hash(code3.secret.as_bytes()).to_hex().to_string();
    let committed = client1
        .commit_join_admission(
            &mac1,
            Duration::from_secs(5),
            &secret3_hash,
            id(&joiner),
            |cur| {
                swarm::propose_add_member(
                    cur,
                    &key1,
                    MemberRecord { id: id(&joiner), label: "joiner".into(), role: Role::Admin, serves: false, color: None },
                )
            },
            |_| Ok(()),
        )
        .await
        .unwrap();
    assert_eq!(committed.epoch, 2);
    world.restart_relay().await;
    pair::cancel_offer(&mac1).await.unwrap();

    // OfferTable is now empty: pair::join gets Denied (404) and recovers epoch 2 via fetch_full_log.
    let recovered = pair::join(joiner.clone(), &code3, "joiner", false, Some(code3.id))
        .await
        .unwrap()
        .expect("joiner must recover durable admission after relay restart");
    assert_eq!(recovered.epoch, 2, "must not mint a duplicate epoch on recovery");
    let latest = client1.pull(&mac1, Duration::from_secs(5)).await.unwrap();
    assert_eq!(latest.epoch, 2);

    // 3b. Outage recovery: relay restarts BEFORE commit lands.
    //     Inviter's fenced commit receives 410 Gone, joiner returns Ok(None), and joiner is not admitted.
    let joiner_b = Arc::new(StateDir::open(world.dir.path().join("joiner-b")).unwrap());
    let code3b = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    let pending_b = Arc::new(tokio::sync::Notify::new());
    let pending_b_cb = pending_b.clone();
    let h3b = mac1.clone();
    let s3b = code3b.secret.clone();
    let wait_b = tokio::spawn(async move {
        pair::wait_offer(&h3b, &s3b, move |_, _, _| {
            pending_b_cb.notify_one();
        })
        .await
        .unwrap()
    });
    let joiner_b_task = joiner_b.clone();
    let code3b_task = code3b.clone();
    let join_b = tokio::spawn(async move {
        pair::join(joiner_b_task, &code3b_task, "joiner-b", false, Some(code3b_task.id)).await
    });
    pending_b.notified().await;

    // Restart relay while Pending (before inviter approves/commits).
    world.restart_relay().await;
    // Now inviter approves: wait_offer sends fenced commit, gets 410 Gone, clears local state.
    pair::decide_offer(&mac1, &code3b.secret, id(&joiner_b), true).unwrap();

    assert!(wait_b.await.unwrap().is_none(), "fenced commit after relay restart must return None (410 Gone)");
    assert!(join_b.await.unwrap().unwrap().is_none(), "joiner must not be admitted when relay restarted before commit");
    assert!(!mac1.path("pairing-outcome.json").exists(), "410 Gone must clear fresh pairing-outcome.json");
    let after_b = client1.pull(&mac1, Duration::from_secs(5)).await.unwrap();
    assert!(!after_b.is_member(&id(&joiner_b)));
    assert_eq!(after_b.epoch, 2);

    // 4. Joining onto an already-swarm-enabled node is rejected immediately.
    let code4 = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    assert!(pair::join(joiner.clone(), &code4, "joiner", false, None).await.is_err());
}

/// Spawns a local TCP passthrough proxy targeting `upstream` (the relay control port) that
/// withholds the server->client HTTP response on the `drop_conn_idx`-th connection (1-indexed)
/// after the client has transmitted its TLS-encrypted HTTP request (`client_bytes >= threshold`),
/// while forwarding all other connections normally.
async fn spawn_reply_drop_proxy(
    upstream: std::net::SocketAddr,
    drop_conn_idx: usize,
    client_bytes_threshold: usize,
) -> (iroh::RelayUrl, Arc<tokio::sync::Notify>, tokio::task::JoinHandle<()>) {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_ctrl_port = listener.local_addr().unwrap().port();
    let proxy_relay_url: iroh::RelayUrl =
        format!("https://127.0.0.1:{}", proxy_ctrl_port - 1).parse().unwrap();
    let dropped = Arc::new(tokio::sync::Notify::new());
    let dropped_tx = dropped.clone();
    let counter = Arc::new(AtomicUsize::new(0));
    let task = tokio::spawn(async move {
        loop {
            let Ok((mut client_sock, _)) = listener.accept().await else {
                return;
            };
            let idx = counter.fetch_add(1, Ordering::SeqCst) + 1;
            let dropped_tx = dropped_tx.clone();
            tokio::spawn(async move {
                let Ok(mut server_sock) = tokio::net::TcpStream::connect(upstream).await else {
                    return;
                };
                if idx != drop_conn_idx {
                    let _ = tokio::io::copy_bidirectional(&mut client_sock, &mut server_sock).await;
                    return;
                }
                let (mut cr, mut cw) = client_sock.split();
                let (mut sr, mut sw) = server_sock.split();
                let client_sent = Arc::new(AtomicUsize::new(0));
                let client_sent_r = client_sent.clone();
                let c2s = async {
                    let mut buf = [0u8; 4096];
                    loop {
                        match cr.read(&mut buf).await {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                if sw.write_all(&buf[..n]).await.is_err() {
                                    break;
                                }
                                client_sent.fetch_add(n, Ordering::SeqCst);
                            }
                        }
                    }
                };
                let s2c = async {
                    let mut buf = [0u8; 4096];
                    let mut first_reply_client_bytes: Option<usize> = None;
                    loop {
                        match sr.read(&mut buf).await {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                // Connection #1 carries both the challenge request and the
                                // follow-up signed request over keep-alive. Forward the challenge
                                // response, then withhold the signed request's response once the
                                // client has transmitted the follow-up request.
                                let sent = client_sent_r.load(Ordering::SeqCst);
                                if sent >= client_bytes_threshold {
                                    match first_reply_client_bytes {
                                        None => first_reply_client_bytes = Some(sent),
                                        Some(prev) if sent >= prev + 100 => {
                                            dropped_tx.notify_one();
                                            std::future::pending::<()>().await;
                                        }
                                        Some(_) => {}
                                    }
                                }
                                if cw.write_all(&buf[..n]).await.is_err() {
                                    break;
                                }
                            }
                        }
                    }
                };
                tokio::select! {
                    _ = c2s => {}
                    _ = s2c => {}
                }
            });
        }
    });
    (proxy_relay_url, dropped, task)
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_offer_silent_submit_and_fenced_commit_reply_drop_recover() {
    let world = World::new().await;
    let mac1 = world.machine("mac1", false);
    world.init_swarm(&mac1, "mac1", vec![]);
    let real_ctrl_addr = std::net::SocketAddr::new(
        world.relay_listen.ip(),
        world.relay_listen.port() + cterm_net::control::CONTROL_PORT_OFFSET,
    );

    // 1. Withheld submit reply: connection #1 carries /v1/join/challenge + /v1/join/request
    //    over keep-alive. The proxy forwards both requests to the relay (transitioning Open ->
    //    Pending) and stalls the /v1/join/request HTTP response. pair::join must time out the
    //    first attempt within SUBMIT_ATTEMPT_TIMEOUT, retry idempotently, and complete admission.
    let (submit_proxy_url, submit_dropped, submit_proxy_task) =
        spawn_reply_drop_proxy(real_ctrl_addr, 1, 500).await;
    let joiner1 = Arc::new(StateDir::open(world.dir.path().join("joiner1")).unwrap());
    let mut code1 = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    code1.relay = submit_proxy_url.to_string();

    let s1 = code1.secret.clone();
    let h1 = mac1.clone();
    let wait1 = tokio::spawn(async move {
        let h2 = h1.clone();
        let s2 = s1.clone();
        pair::wait_offer(&h1, &s1, move |remote, _, _| {
            pair::decide_offer(&h2, &s2, remote, true).unwrap();
        })
        .await
        .unwrap()
    });
    let joined1 = pair::join(joiner1.clone(), &code1, "joiner1", false, Some(code1.id))
        .await
        .unwrap()
        .expect("join must recover from silent submit reply drop via idempotent retry");
    tokio::time::timeout(Duration::from_secs(5), submit_dropped.notified())
        .await
        .expect("proxy must have injected submit reply drop");
    assert_eq!(joined1.epoch, 2);
    assert_eq!(wait1.await.unwrap(), Some((id(&joiner1), "joiner1".to_string())));
    submit_proxy_task.abort();

    // 2. Dropped fenced commit reply after durable write: connection #1 carries /v1/auth/challenge
    //    + POST /v1/swarm/commit?offer_hash=...&offer_joiner=... over keep-alive.
    //    The relay durably commits epoch 3, then the proxy drops the 200 OK response.
    //    commit_join_admission returns Transport error while pairing-outcome.json is preserved,
    //    and reconcile_offer confirms admission without minting epoch 4.
    let (commit_proxy_url, commit_dropped, commit_proxy_task) =
        spawn_reply_drop_proxy(real_ctrl_addr, 1, 500).await;
    let joiner2 = Arc::new(StateDir::open(world.dir.path().join("joiner2")).unwrap());
    let code2 = pair::offer(&mac1, "mac1", pair::OFFER_TTL).await.unwrap();
    let joiner2_client =
        ControlClient::new(&world.relay_url, &world.relay_ca, joiner2.node_key().unwrap()).unwrap();
    assert_eq!(
        joiner2_client
            .submit_join_request(code2.id, &code2.secret, "joiner2", false, Duration::from_secs(5))
            .await
            .unwrap(),
        cterm_net::control::JoinSubmitStatus::Pending
    );

    let key1 = mac1.node_key().unwrap();
    let proxy_client = ControlClient::new(&commit_proxy_url, &world.relay_ca, key1.clone()).unwrap();
    let hash2 = blake3::hash(code2.secret.as_bytes()).to_hex().to_string();
    let commit_err = proxy_client
        .commit_join_admission(
            &mac1,
            Duration::from_secs(2),
            &hash2,
            id(&joiner2),
            |cur| {
                swarm::propose_add_member(
                    cur,
                    &key1,
                    MemberRecord {
                        id: id(&joiner2),
                        label: "joiner2".into(),
                        role: Role::Admin,
                        serves: false,
                        color: None,
                    },
                )
            },
            |cur| {
                let receipt = serde_json::json!({
                    "swarm_id": cur.swarm_id,
                    "remote": id(&joiner2),
                    "label": "joiner2",
                    "epoch": cur.epoch + 1,
                });
                cterm_net::state::write_private(
                    &mac1.path("pairing-outcome.json"),
                    receipt.to_string().as_bytes(),
                )
            },
        )
        .await
        .expect_err("dropped fenced commit reply must surface as Transport error");
    assert!(matches!(commit_err, cterm_net::control::ControlError::Transport(_)));
    tokio::time::timeout(Duration::from_secs(5), commit_dropped.notified())
        .await
        .expect("proxy must have injected fenced commit reply drop");
    commit_proxy_task.abort();

    // Relay durably committed epoch 3 despite the dropped reply; reconcile_offer confirms it
    // without minting a duplicate epoch, and joiner2 installs epoch 3.
    assert_eq!(
        pair::reconcile_offer(&mac1).await.unwrap(),
        Some((id(&joiner2), "joiner2".into(), true))
    );
    let installed2 = pair::join(joiner2.clone(), &code2, "joiner2", false, Some(code2.id))
        .await
        .unwrap()
        .expect("joiner2 must install durably committed epoch 3");
    assert_eq!(installed2.epoch, 3, "must not mint a duplicate epoch");
}


#[tokio::test(flavor = "multi_thread")]
async fn swarm_relay_init_cleans_legacy_and_enforces_locks_and_fail_closed() {
    let mut world = World::new().await;
    let mac1 = world.machine("mac1", false);
    let peer = world.machine("peer", false);

    let key1 = mac1.node_key().unwrap();
    let genesis = swarm::create_genesis(
        &key1,
        "mac1",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();

    // 1. relay::init_swarm cleans up stale legacy `allowed` and `swarm.enabled` files.
    std::fs::write(world.relay_dir.join("allowed"), b"stale\n").unwrap();
    std::fs::write(world.relay_dir.join("swarm.enabled"), b"1\n").unwrap();
    let v = relay::init_swarm(&world.relay_dir, &gbytes).unwrap();
    assert_eq!(v.epoch, 1);
    assert!(!world.relay_dir.join("allowed").exists());
    assert!(!world.relay_dir.join("swarm.enabled").exists());

    // 2. Different genesis is rejected (even when relay is stopped).
    world.stop_relay();
    let other_key = iroh::SecretKey::generate();
    let other_genesis = swarm::create_genesis(
        &other_key,
        "other",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![],
    )
    .unwrap();
    assert!(
        relay::init_swarm(&world.relay_dir, &swarm::serialize_log(&other_genesis.entries).unwrap())
            .is_err()
    );

    // 3. Advance relay to epoch 2, verify live re-import is rejected while relay holds relay.lock,
    //    and offline re-import preserves epoch 2.
    world.restart_relay().await;
    swarm::install_verified_log(&mac1, &gbytes).unwrap();
    let client1 = ControlClient::from_state(&mac1).unwrap();
    let ep2 = client1
        .commit_with_rebase(&mac1, Duration::from_secs(5), |cur| {
            swarm::propose_add_member(
                cur,
                &key1,
                MemberRecord { id: id(&peer), label: "peer".into(), role: Role::Admin, serves: false, color: None },
            )
        })
        .await
        .unwrap();
    assert_eq!(ep2.epoch, 2);
    swarm::install_verified_log(&peer, &swarm::serialize_log(&ep2.entries).unwrap()).unwrap();
    assert!(
        relay::init_swarm(&world.relay_dir, &gbytes).is_err(),
        "live init_swarm re-import while initialized relay holds relay.lock must fail"
    );
    world.stop_relay();
    let preserved = relay::init_swarm(&world.relay_dir, &gbytes).unwrap();
    assert_eq!(preserved.epoch, 2, "offline re-running init_swarm must preserve newer verified tip");

    // 4. Stopping relay makes strict pull fail (never succeeds on stale cache).
    assert!(client1.pull(&mac1, Duration::from_secs(1)).await.is_err());

    // 5. Corrupt host swarm.log fails closed even when dialed by an enrolled swarm member.
    world.restart_relay().await;
    let marker = world.host(mac1.clone()).await;
    std::fs::write(mac1.path("swarm.log"), b"corrupt!\n").unwrap();
    std::fs::set_permissions(mac1.path("swarm.log"), std::fs::Permissions::from_mode(0o600)).unwrap();

    let res = dial::connect(peer, id(&mac1), &[], Duration::from_secs(10)).await;
    // Enrolled peer passes its own dial-side checks and connects to mac1; write to trigger
    // QUIC stream delivery so mac1's serve_mux executes load_state_swarm and rejects it.
    let mut stream = res.expect("enrolled peer should pass local dial checks and reach mac1");
    let _ = stream.send.write_all(b"ping\n").await;
    let mut buf = [0u8; 16];
    let n = tokio::time::timeout(Duration::from_secs(5), stream.recv.read(&mut buf))
        .await
        .expect("host must close stream promptly on corrupt swarm.log")
        .unwrap_or(None);
    assert!(n.is_none(), "corrupt host must not serve mux data");
    assert!(!marker.exists(), "corrupt swarm.log must fail closed");
}

async fn leave_command(state: &StateDir, flags: &[&str]) -> std::process::Output {
    tokio::process::Command::new(env!("CARGO_BIN_EXE_cterm-net"))
        .arg("--state-dir")
        .arg(state.path(""))
        .args(["swarm", "leave"])
        .args(flags)
        .output()
        .await
        .unwrap()
}

const LEAVE_LOCAL_FILES: &[&str] = &["addresses", "serve-addrs", "pairing.json"];
const LEAVE_REMOVED_FILES: &[&str] =
    &["relay", "relay-ca.der", "swarm.log", "node.key", "pairing-outcome.json"];

fn seed_leave_local_files(state: &StateDir) {
    for file in LEAVE_LOCAL_FILES {
        cterm_net::state::write_private(&state.path(file), b"previous enrollment\n").unwrap();
    }
}

fn assert_left(state: &StateDir, old_id: EndpointId) {
    for file in LEAVE_LOCAL_FILES.iter().chain(LEAVE_REMOVED_FILES) {
        assert!(!state.path(file).exists(), "{file} survived leave");
    }
    assert_ne!(id(state), old_id);
}

fn assert_leave_success(output: std::process::Output) {
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_leave_commits_self_kick_and_rejects_late_log_save() {
    let world = World::new().await;
    let leaving = world.machine("leaving", false);
    let remaining = world.machine("remaining", false);
    let old_key = leaving.node_key().unwrap();
    let old_id = old_key.public();
    world.init_swarm(
        &leaving,
        "leaving",
        vec![MemberRecord { id: id(&remaining), label: "remaining".into(), role: Role::Admin, serves: false, color: None }],
    );
    let local = swarm::load_state_swarm(&leaving).unwrap().unwrap();
    let bytes = swarm::serialize_log(&local.entries).unwrap();
    swarm::install_verified_log(&remaining, &bytes).unwrap();
    let proof = swarm::propose_kick(&local, &old_key, old_id).unwrap().unwrap();
    seed_leave_local_files(&leaving);

    assert_leave_success(leave_command(&leaving, &[]).await);
    assert_left(&leaving, old_id);
    let updated = ControlClient::from_state(&remaining)
        .unwrap()
        .pull(&remaining, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(updated.entries.last(), Some(&proof));
    assert!(updated.revoked.contains(&old_id));
    assert!(updated.is_admin(&id(&remaining)));

    assert!(swarm::save_state_swarm_monotonic(&leaving, &updated).is_err());
    assert!(!leaving.path("swarm.log").exists(), "late save recreated enrollment");
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_leave_refuses_last_admin() {
    let world = World::new().await;
    let founder = world.machine("founder", false);
    world.init_swarm(&founder, "founder", vec![]);
    let old_id = id(&founder);
    let before = std::fs::read(founder.path("swarm.log")).unwrap();
    seed_leave_local_files(&founder);

    let output = leave_command(&founder, &[]).await;
    assert!(!output.status.success());
    let err = String::from_utf8_lossy(&output.stderr);
    assert!(err.contains("last remaining admin"), "{err}");
    assert_eq!(id(&founder), old_id);
    assert_eq!(std::fs::read(founder.path("swarm.log")).unwrap(), before);
    assert!(founder.path("addresses").exists());
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_leave_offline_preserves_state_until_explicit_forget() {
    let mut world = World::new().await;
    let founder = world.machine("founder", false);
    let other = world.machine("other", false);
    world.init_swarm(
        &founder,
        "founder",
        vec![MemberRecord { id: id(&other), label: "other".into(), role: Role::Admin, serves: false, color: None }],
    );
    let old_id = id(&founder);
    let before = std::fs::read(founder.path("swarm.log")).unwrap();
    seed_leave_local_files(&founder);
    world.stop_relay();

    let output = leave_command(&founder, &[]).await;
    assert!(!output.status.success());
    let err = String::from_utf8_lossy(&output.stderr);
    assert!(err.contains("could not confirm membership"), "{err}");
    assert_eq!(id(&founder), old_id);
    assert_eq!(std::fs::read(founder.path("swarm.log")).unwrap(), before);
    assert!(founder.path("addresses").exists());

    for file in ["swarm.log", "node.key", "relay", "pairing-outcome.json"] {
        cterm_net::state::write_private(&founder.path(file), b"corrupt\n").unwrap();
    }
    assert_leave_success(leave_command(&founder, &["--forget-only"]).await);
    assert_left(&founder, old_id);
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_leave_accepts_fresh_or_persisted_revocation() {
    let mut world = World::new().await;
    let founder = world.machine("founder", false);
    let fresh = world.machine("fresh", false);
    let cached = world.machine("cached", false);
    let fresh_id = id(&fresh);
    let cached_id = id(&cached);
    world.init_swarm(
        &founder,
        "founder",
        vec![
            MemberRecord { id: fresh_id, label: "fresh".into(), role: Role::Admin, serves: false, color: None },
            MemberRecord { id: cached_id, label: "cached".into(), role: Role::Admin, serves: false, color: None },
        ],
    );
    let local = swarm::load_state_swarm(&founder).unwrap().unwrap();
    let bytes = swarm::serialize_log(&local.entries).unwrap();
    swarm::install_verified_log(&fresh, &bytes).unwrap();
    swarm::install_verified_log(&cached, &bytes).unwrap();
    let client = ControlClient::from_state(&founder).unwrap();
    let key = founder.node_key().unwrap();
    for kicked in [fresh_id, cached_id] {
        client
            .commit_with_rebase(&founder, Duration::from_secs(2), |cur| {
                swarm::propose_kick(cur, &key, kicked)
            })
            .await
            .unwrap();
    }

    assert_leave_success(leave_command(&fresh, &[]).await);
    assert_left(&fresh, fresh_id);
    let revoked = swarm::load_state_swarm(&founder).unwrap().unwrap();
    swarm::save_state_swarm_monotonic(&cached, &revoked).unwrap();
    world.stop_relay();
    assert_leave_success(leave_command(&cached, &[]).await);
    assert_left(&cached, cached_id);
}

#[tokio::test]
async fn swarm_leave_resets_configured_relay_without_enrollment() {
    let mut world = World::new().await;
    let state = world.machine("unenrolled", false);
    let old_id = id(&state);
    seed_leave_local_files(&state);
    world.stop_relay();
    assert_leave_success(leave_command(&state, &[]).await);
    assert_left(&state, old_id);
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_host_started_before_relay_init_recovers_without_restart() {
    // Models Stage 2 -> Stage 3 migration: serving host installs genesis and starts serving
    // BEFORE `relay init-swarm` runs on the relay. The watcher receives retryable 503 (NOT 403)
    // and recovers automatically once Stage 3 activates genesis on the relay — no host restart.
    let world = World::new().await;
    let host = world.machine("host", false);
    let client = world.machine("client", false);
    let host_key = host.node_key().unwrap();

    let genesis = swarm::create_genesis(
        &host_key,
        "host",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![MemberRecord {
            id: id(&client),
            label: "client".into(),
            role: Role::Admin,
            serves: false,
            color: None,
        }],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&host, &gbytes).unwrap();
    swarm::install_verified_log(&client, &gbytes).unwrap();

    // Stage 2: host starts serving BEFORE relay has swarm.enabled / swarm.log!
    let short_lease = LeaseConfig {
        ttl: Duration::from_millis(800),
        heartbeat: Duration::from_millis(200),
    };
    world.host_with_lease(host.clone(), short_lease).await;

    // Wait long enough for the host's watcher to hit the uninitialized relay multiple times.
    tokio::time::sleep(Duration::from_millis(400)).await;

    // Stage 3: activate genesis on relay WITHOUT restarting the host.
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    // Give watcher a moment to connect and emit LeaseValid, then verify client dials cleanly.
    let mut connected = None;
    for _ in 0..30 {
        if let Ok(stream) = dial::connect(client.clone(), id(&host), &[], Duration::from_secs(5)).await {
            connected = Some(stream);
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let mut stream = connected.expect("host must recover and admit sessions once relay activates genesis");
    stream.send.write_all(b"ok").await.unwrap();
    let mut buf = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(5), stream.recv.read_exact(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buf, b"ok");
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_serve_closes_raw_peer_when_disk_kick_persisted_during_reconnect() {
    // Verifies P1 fix: a raw peer with NO dial-side revocation watcher connects to `host`.
    // While `host`'s watch briefly disconnects and reconnects (well before lease expiry),
    // another process persists a kick of `peer` to `host`'s disk and commits it on the relay.
    // On reconnect, `host`'s watcher must publish the newer disk epoch to `SessionGate` and
    // close the raw peer's active connection even though the relay sends no new entry on watch.
    let mut world = World::new().await;
    let host = world.machine("host", false);
    let peer = world.machine("peer", false);
    let host_key = host.node_key().unwrap();

    let genesis = swarm::create_genesis(
        &host_key,
        "host",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![MemberRecord {
            id: id(&peer),
            label: "peer".into(),
            role: Role::Admin,
            serves: false,
            color: None,
        }],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&host, &gbytes).unwrap();
    swarm::install_verified_log(&peer, &gbytes).unwrap();
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    // Long lease TTL so lease expiry does NOT close the session — only publishing the disk kick does.
    let long_lease = LeaseConfig {
        ttl: Duration::from_secs(30),
        heartbeat: Duration::from_millis(300),
    };
    let (_marker, direct) = world.host_with_direct_and_lease(host.clone(), long_lease).await;

    // Connect a RAW peer directly (no dial-side watcher!) so it stays open across restart_relay.
    let ep_peer = endpoint::bind(&peer, &[], Relay::Off).await.unwrap();
    let addr_host = EndpointAddr::new(id(&host)).with_ip_addr(direct);
    let conn = ep_peer.connect(addr_host, MUX_ALPN).await.unwrap();
    let (mut send, mut recv) = conn.open_bi().await.unwrap();
    send.write_all(b"hi").await.unwrap();
    let mut b = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(5), recv.read_exact(&mut b))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&b, b"hi");

    // Restart relay (drops host's watch stream while lease is still valid for ~30s), then
    // commit kick of `peer` via ControlClient (which persists epoch 2 to `host`'s disk!).
    world.restart_relay().await;
    let client = ControlClient::from_state(&host).unwrap();
    client
        .commit_with_rebase(&host, Duration::from_secs(5), |cur| {
            swarm::propose_kick(cur, &host_key, id(&peer))
        })
        .await
        .unwrap();

    // Host's reconnecting watcher must publish epoch 2 from disk and close the raw peer's conn!
    let closed = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    assert!(
        closed.is_ok(),
        "host must close raw peer connection when disk-persisted kick is loaded on watch reconnect"
    );
    ep_peer.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_serve_fails_closed_when_local_key_unreadable_on_reconnect() {
    let mut world = World::new().await;
    let host = world.machine("host", false);
    let peer = world.machine("peer", false);
    let host_key = host.node_key().unwrap();

    let genesis = swarm::create_genesis(
        &host_key,
        "host",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![MemberRecord {
            id: id(&peer),
            label: "peer".into(),
            role: Role::Admin,
            serves: false,
            color: None,
        }],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&host, &gbytes).unwrap();
    swarm::install_verified_log(&peer, &gbytes).unwrap();
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    let long_lease = LeaseConfig {
        ttl: Duration::from_secs(30),
        heartbeat: Duration::from_millis(300),
    };
    let (_marker, direct) = world.host_with_direct_and_lease(host.clone(), long_lease).await;

    let ep_peer = endpoint::bind(&peer, &[], Relay::Off).await.unwrap();
    let addr_host = EndpointAddr::new(id(&host)).with_ip_addr(direct);
    let conn = ep_peer.connect(addr_host, MUX_ALPN).await.unwrap();
    let (mut send, mut recv) = conn.open_bi().await.unwrap();
    send.write_all(b"hi").await.unwrap();
    let mut b = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(5), recv.read_exact(&mut b))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&b, b"hi");

    // Corrupt local node.key permissions/contents so node_key() fails when watcher reconnects.
    std::fs::write(host.path("node.key"), b"short").unwrap();
    world.restart_relay().await;

    let closed = tokio::time::timeout(Duration::from_secs(5), conn.closed()).await;
    assert!(
        closed.is_ok(),
        "host must fail closed and close active raw peer when node.key becomes unreadable on reconnect"
    );
    ep_peer.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_offer_race_two_identities_second_cannot_inherit_approval() {
    let world = World::new().await;
    let host = world.machine("host", false);
    world.init_swarm(&host, "host", vec![]);

    let first = Arc::new(StateDir::open(world.dir.path().join("first")).unwrap());
    let second = Arc::new(StateDir::open(world.dir.path().join("second")).unwrap());
    let code = pair::offer(&host, "host", pair::OFFER_TTL).await.unwrap();
    let secret = code.secret.clone();

    let pending_notify = Arc::new(tokio::sync::Notify::new());
    let pending_cb = pending_notify.clone();
    let host_wait = host.clone();
    let first_id = id(&first);
    let wait_secret = secret.clone();
    let wait_task = tokio::spawn(async move {
        pair::wait_offer(&host_wait, &wait_secret, move |remote, _, _| {
            assert_eq!(remote, first_id);
            pending_cb.notify_one();
        })
        .await
        .unwrap()
    });

    let code_a = code.clone();
    let j1 = tokio::spawn(async move { pair::join(first.clone(), &code_a, "first", false, None).await });

    // Wait deterministically until `first` has claimed Pending, then race `second` with the same secret.
    pending_notify.notified().await;
    let r2 = pair::join(second.clone(), &code, "second", false, None).await.unwrap();
    assert!(r2.is_none(), "racing second identity must be rejected (busy) and never inherit approval");

    // Now approve `first` and verify only `first` is admitted.
    pair::decide_offer(&host, &secret, first_id, true).unwrap();
    let r1 = j1.await.unwrap().unwrap();
    assert!(r1.is_some(), "approved first identity must join");
    assert_eq!(wait_task.await.unwrap(), Some((first_id, "first".to_string())));

    let committed = swarm::load_state_swarm(&host).unwrap().unwrap();
    assert!(committed.is_member(&first_id));
    assert_eq!(committed.members.len(), 2, "only host + first should be in swarm");
}


#[tokio::test(flavor = "multi_thread")]
async fn swarm_serve_enforces_self_serves_false_closes_active_and_refuses_new() {
    let world = World::new().await;
    let host = world.machine("host", false);
    let peer = world.machine("peer", false);
    let host_key = host.node_key().unwrap();

    let genesis = swarm::create_genesis(
        &host_key,
        "host",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![MemberRecord {
            id: id(&peer),
            label: "peer".into(),
            role: Role::Admin,
            serves: false,
            color: None,
        }],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&host, &gbytes).unwrap();
    swarm::install_verified_log(&peer, &gbytes).unwrap();
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    world.host(host.clone()).await;
    let host_addr = EndpointAddr::new(id(&host)).with_relay_url(world.relay_url.clone());

    // Establish active raw peer connection over relay while host.serves == true.
    let ep_peer = endpoint::bind(&peer, &[], Relay::Configured).await.unwrap();
    let conn = ep_peer.connect(host_addr.clone(), MUX_ALPN).await.unwrap();
    let (mut send, mut recv) = conn.open_bi().await.unwrap();
    send.write_all(b"ok").await.unwrap();
    let mut b = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(5), recv.read_exact(&mut b))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&b, b"ok");

    // Flip host's `serves` flag to `false` on the relay while `cterm-net serve` keeps running.
    let client = ControlClient::from_state(&host).unwrap();
    client
        .commit_with_rebase(&host, Duration::from_secs(5), |cur| {
            swarm::propose_set_serves(cur, &host_key, id(&host), false)
        })
        .await
        .unwrap();

    // Active connection must close promptly.
    assert!(
        tokio::time::timeout(Duration::from_secs(5), conn.closed()).await.is_ok(),
        "serve must close active connections when self.serves becomes false"
    );

    // New connection to the still-running serve must be refused.
    let conn2 = ep_peer.connect(host_addr, MUX_ALPN).await.unwrap();
    if let Ok((mut s2, mut r2)) = conn2.open_bi().await {
        let _ = s2.write_all(b"no").await;
        let mut buf = [0u8; 2];
        let res = tokio::time::timeout(Duration::from_secs(5), r2.read(&mut buf)).await;
        assert!(res.is_ok() && !matches!(res.unwrap(), Ok(Some(n)) if n > 0), "new stream must not succeed");
    }
    ep_peer.close().await;
}


#[tokio::test(flavor = "multi_thread")]
async fn swarm_continuous_watch_enforces_local_disk_kick_on_heartbeat() {
    // Even if `/watch` stays continuously connected and does not receive a push (e.g. lagging/
    // withholding relay), a locally persisted kick on disk is enforced on the very next heartbeat.
    let world = World::new().await;
    let host = world.machine("host", false);
    let peer = world.machine("peer", false);
    let host_key = host.node_key().unwrap();

    let genesis = swarm::create_genesis(
        &host_key,
        "host",
        true,
        RelayInfo::from_der(world.relay_url.clone(), &world.relay_ca),
        vec![MemberRecord {
            id: id(&peer),
            label: "peer".into(),
            role: Role::Admin,
            serves: false,
            color: None,
        }],
    )
    .unwrap();
    let gbytes = swarm::serialize_log(&genesis.entries).unwrap();
    swarm::install_verified_log(&host, &gbytes).unwrap();
    swarm::install_verified_log(&peer, &gbytes).unwrap();
    relay::init_swarm(&world.relay_dir, &gbytes).unwrap();

    let lease = LeaseConfig {
        ttl: Duration::from_secs(30),
        heartbeat: Duration::from_millis(200),
    };
    world.host_with_lease(host.clone(), lease).await;

    let ep_peer = endpoint::bind(&peer, &[], Relay::Configured).await.unwrap();
    let conn = ep_peer
        .connect(
            EndpointAddr::new(id(&host)).with_relay_url(world.relay_url.clone()),
            MUX_ALPN,
        )
        .await
        .unwrap();
    let (mut send, mut recv) = conn.open_bi().await.unwrap();
    send.write_all(b"hi").await.unwrap();
    let mut b = [0u8; 2];
    tokio::time::timeout(Duration::from_secs(5), recv.read_exact(&mut b))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&b, b"hi");

    // Persist kick ONLY to host's local disk (simulating a withholding relay that never pushed epoch 2).
    let kick_entry = swarm::propose_kick(&genesis, &host_key, id(&peer)).unwrap().unwrap();
    let kicked = swarm::verify_next_entry(&genesis, &kick_entry).unwrap();
    swarm::save_state_swarm_monotonic(&host, &kicked).unwrap();

    // Within ~1 heartbeat (200ms), host's continuously connected watcher must detect the local disk
    // kick and close the active raw peer connection!
    assert!(
        tokio::time::timeout(Duration::from_secs(3), conn.closed()).await.is_ok(),
        "continuous watch must enforce locally persisted kick on heartbeat"
    );
    ep_peer.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_kicked_joiner_cannot_replay_unacked_offer_for_roster() {
    use cterm_net::control::{ControlError, JoinSubmitStatus, JoinWaitStatus};

    let world = World::new().await;
    let host = world.machine("host", false);
    world.init_swarm(&host, "host", vec![]);
    let guest = world.machine("guest", false);

    let code = pair::offer(&host, "host", pair::OFFER_TTL).await.unwrap();
    let secret = code.secret.clone();
    let h_wait = host.clone();
    let waiter = tokio::spawn(async move {
        pair::wait_offer(&h_wait, &secret, |remote, _, _| {
            pair::decide_offer(&h_wait, &secret, remote, true).unwrap();
        })
        .await
        .unwrap()
    });

    // Guest submits join request, host admits it, then host kicks guest BEFORE guest fetches log.
    let guest_client =
        ControlClient::new(&world.relay_url, &world.relay_ca, guest.node_key().unwrap()).unwrap();
    assert_eq!(
        guest_client
            .submit_join_request(code.id, &code.secret, "guest", false, Duration::from_secs(5))
            .await
            .unwrap(),
        JoinSubmitStatus::Pending
    );
    assert_eq!(waiter.await.unwrap(), Some((id(&guest), "guest".to_string())));

    let key = host.node_key().unwrap();
    ControlClient::from_state(&host)
        .unwrap()
        .commit_with_rebase(&host, Duration::from_secs(5), |cur| {
            swarm::propose_kick(cur, &key, id(&guest))
        })
        .await
        .unwrap();

    assert_eq!(
        guest_client
            .wait_join_request(code.id, &code.secret, Duration::from_secs(5))
            .await
            .unwrap(),
        JoinWaitStatus::Denied
    );
    assert!(matches!(
        guest_client.fetch_full_log(Duration::from_secs(5)).await,
        Err(ControlError::Revoked(_))
    ));
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_cancel_after_submit_preserves_admission_through_relay_outage() {
    let mut world = World::new().await;
    let host = world.machine("host", false);
    world.init_swarm(&host, "host", vec![]);
    let guest = world.machine("guest", false);
    let key = host.node_key().unwrap();
    let original = swarm::load_state_swarm(&host).unwrap().unwrap();

    // Arrange interrupted post-commit submission explicitly: commit on relay + pairing-outcome.json.
    let committed = ControlClient::from_state(&host)
        .unwrap()
        .commit_with_rebase(&host, Duration::from_secs(5), |cur| {
            swarm::propose_add_member(
                cur,
                &key,
                MemberRecord {
                    id: id(&guest),
                    label: "guest".into(),
                    role: Role::Admin,
                    serves: false,
                    color: None,
                },
            )
        })
        .await
        .unwrap();
    let receipt = serde_json::json!({
        "swarm_id": original.swarm_id,
        "remote": id(&guest),
        "label": "guest",
        "epoch": committed.epoch,
    });
    cterm_net::state::write_private(
        &host.path("pairing-outcome.json"),
        receipt.to_string().as_bytes(),
    )
    .unwrap();

    assert!(pair::cancel_offer(&host).await.is_err(), "cannot claim the submission was cancelled");
    world.stop_relay();
    assert!(pair::reconcile_offer(&host).await.is_err());
    assert!(pair::offer(&host, "new", pair::OFFER_TTL).await.is_err());
    world.restart_relay().await;
    assert_eq!(pair::reconcile_offer(&host).await.unwrap(), Some((id(&guest), "guest".into(), true)));
    pair::offer(&host, "new", pair::OFFER_TTL).await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_cancel_fences_a_late_admission_before_reporting_absence() {
    let world = World::new().await;
    let host = world.machine("host", false);
    world.init_swarm(&host, "host", vec![]);
    let key = host.node_key().unwrap();
    let guest = iroh::SecretKey::generate().public();
    let original = swarm::load_state_swarm(&host).unwrap().unwrap();
    let late = swarm::propose_add_member(&original, &key, MemberRecord {
        id: guest, label: "late".into(), role: Role::Admin, serves: false, color: None,
    }).unwrap().unwrap();

    // Crash after recording the submission but before its HTTP request reaches the relay.
    let receipt = serde_json::json!({
        "swarm_id": original.swarm_id, "remote": guest, "label": "late", "epoch": original.epoch + 1
    });
    cterm_net::state::write_private(&host.path("pairing-outcome.json"), receipt.to_string().as_bytes()).unwrap();
    assert_eq!(pair::reconcile_offer(&host).await.unwrap(), Some((guest, "late".into(), false)));
    let current = ControlClient::from_state(&host).unwrap().pull(&host, Duration::from_secs(5)).await.unwrap();
    assert_eq!(current.members, original.members);
    assert!(swarm::verify_next_entry(&current, &late).is_err(), "a late request cannot take the slot");
}

#[tokio::test(flavor = "multi_thread")]
async fn swarm_cancel_during_committing_prevents_recovery_admission() {
    let world = World::new().await;
    let host = world.machine("host", false);
    world.init_swarm(&host, "host", vec![]);

    let joiner = Arc::new(StateDir::open(world.dir.path().join("joiner")).unwrap());
    let code = pair::offer(&host, "host", pair::OFFER_TTL).await.unwrap();
    // Put offer in `committing` without committing on relay, then cancel it.
    let committing_json = serde_json::json!({
        "secret": code.secret,
        "seq": 1,
        "expires": u64::MAX / 2,
        "label": "host",
        "state": { "kind": "committing", "remote": id(&joiner).to_string(), "label": "joiner", "serves": false }
    });
    std::fs::write(host.path("pairing.json"), serde_json::to_vec(&committing_json).unwrap()).unwrap();
    std::fs::set_permissions(host.path("pairing.json"), std::fs::Permissions::from_mode(0o600)).unwrap();
    pair::cancel_offer(&host).await.unwrap();

    assert!(pair::join(joiner.clone(), &code, "joiner", false, Some(code.id)).await.unwrap().is_none());
    let committed = swarm::load_state_swarm(&host).unwrap().unwrap();
    assert!(!committed.is_member(&id(&joiner)), "cancelled committing offer must never admit joiner");
}


#[tokio::test(flavor = "multi_thread")]
async fn swarm_cancel_before_commit_retry_prevents_admission() {
    let world = World::new().await;
    let host = world.machine("host", false);
    world.init_swarm(&host, "host", vec![]);
    let key = host.node_key().unwrap();
    let target = iroh::SecretKey::generate().public();

    let client = ControlClient::from_state(&host).unwrap();
    let res = client
        .commit_with_rebase_guarded(
            &host,
            Duration::from_secs(5),
            |cur| {
                swarm::propose_add_member(
                    cur,
                    &key,
                    MemberRecord { id: target, label: "late".into(), role: Role::Admin, serves: false, color: None },
                )
            },
            |_| anyhow::bail!("offer cancelled before commit submission"),
        )
        .await;
    assert!(res.is_err(), "guarded commit must abort when cancellation hook fires");

    let latest = client.pull(&host, Duration::from_secs(5)).await.unwrap();
    assert!(!latest.is_member(&target), "cancelled commit must not land on relay");
}

#[tokio::test(flavor = "multi_thread")]
async fn serve_and_dial_share_endpoint_without_relay_collision() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let world = World::new().await;
    let host_a = world.machine("host-a", false);
    let host_b = world.machine("host-b", false);
    let id_a = id(&host_a);
    let id_b = id(&host_b);

    world.init_swarm(
        &host_a,
        "host-a",
        vec![MemberRecord { id: id_b, label: "host-b".into(), role: Role::Admin, serves: true, color: None }],
    );
    // Install the same genesis log on host-b.
    let log_bytes = std::fs::read(host_a.path("swarm.log")).unwrap();
    swarm::install_verified_log(&host_b, &log_bytes).unwrap();

    world.host(host_a.clone()).await;
    world.host(host_b.clone()).await;

    assert!(host_a.dial_proxy_socket_path().exists(), "host-a serve.sock must exist");
    assert!(host_b.dial_proxy_socket_path().exists(), "host-b serve.sock must exist");

    let bin = env!("CARGO_BIN_EXE_cterm-net");

    // 1. Open persistent dial A -> B through host-a's serve.sock.
    let mut a_to_b = tokio::process::Command::new(bin)
        .args(["--state-dir", host_a.path("").to_str().unwrap(), "dial", &id_b.to_string()])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut a_in = a_to_b.stdin.take().unwrap();
    let mut a_out = BufReader::new(a_to_b.stdout.take().unwrap());
    a_in.write_all(b"ping-a-to-b\n").await.unwrap();
    a_in.flush().await.unwrap();
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(10), a_out.read_line(&mut line))
        .await
        .expect("A->B echo timed out")
        .unwrap();
    assert_eq!(line, "ping-a-to-b\n");

    // 2. While A -> B is STILL OPEN, dial B -> A (previously timed out because A's dial
    //    replaced A's serve as the active EndpointId on the relay).
    let mut b_to_a = tokio::process::Command::new(bin)
        .args(["--state-dir", host_b.path("").to_str().unwrap(), "dial", &id_a.to_string()])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut b_in = b_to_a.stdin.take().unwrap();
    let mut b_out = BufReader::new(b_to_a.stdout.take().unwrap());
    b_in.write_all(b"ping-b-to-a\n").await.unwrap();
    b_in.flush().await.unwrap();
    line.clear();
    tokio::time::timeout(Duration::from_secs(10), b_out.read_line(&mut line))
        .await
        .expect("B->A echo timed out while A->B was open")
        .unwrap();
    assert_eq!(line, "ping-b-to-a\n");

    // 3. Verify original A -> B stream is still healthy while B -> A is open.
    a_in.write_all(b"still-alive\n").await.unwrap();
    a_in.flush().await.unwrap();
    line.clear();
    tokio::time::timeout(Duration::from_secs(10), a_out.read_line(&mut line))
        .await
        .expect("A->B second echo timed out")
        .unwrap();
    assert_eq!(line, "still-alive\n");

    drop(a_in);
    drop(b_in);
    let _ = tokio::time::timeout(Duration::from_secs(5), a_to_b.wait()).await;
    let _ = tokio::time::timeout(Duration::from_secs(5), b_to_a.wait()).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn stalled_shared_dial_recovers_on_first_attempt_and_preserves_active_sessions() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let world = World::new().await;
    let host_a = world.machine("host-a", false);
    let host_b = world.machine("host-b", false);
    let host_c = world.machine("host-c", false);
    let id_b = id(&host_b);
    let id_c = id(&host_c);

    world.init_swarm(
        &host_a,
        "host-a",
        vec![
            MemberRecord { id: id_b, label: "host-b".into(), role: Role::Admin, serves: true, color: None },
            MemberRecord { id: id_c, label: "host-c".into(), role: Role::Admin, serves: true, color: None },
        ],
    );
    let log_bytes = std::fs::read(host_a.path("swarm.log")).unwrap();
    swarm::install_verified_log(&host_b, &log_bytes).unwrap();
    swarm::install_verified_log(&host_c, &log_bytes).unwrap();

    // Start host-a only; host-b is initially unreachable so the initial QUIC handshake stalls
    // past STALE_RETRY_DELAY (4s).
    world.host(host_a.clone()).await;
    let bin = env!("CARGO_BIN_EXE_cterm-net");

    let mut a_to_b = tokio::process::Command::new(bin)
        .args(["--state-dir", host_a.path("").to_str().unwrap(), "dial", &id_b.to_string()])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut a_in = a_to_b.stdin.take().unwrap();
    let mut a_out = BufReader::new(a_to_b.stdout.take().unwrap());

    // Bring host-b online after the initial dial has stalled past BOTH STALE_RETRY_DELAY (4s)
    // and REBIND_RETRY_DELAY (4s), exercising the idle endpoint rebind recovery path.
    tokio::time::sleep(Duration::from_secs(9)).await;
    world.host(host_b.clone()).await;

    a_in.write_all(b"recovered-first-try\n").await.unwrap();
    a_in.flush().await.unwrap();
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(10), a_out.read_line(&mut line))
        .await
        .expect("first dial attempt should recover via idle rebind without manual retry")
        .unwrap();
    assert_eq!(line, "recovered-first-try\n");

    // Now dial offline host-c through host-a's serve.sock while A -> B is active.
    // Even if host-c stalls past both retry timers, serve must NOT close its endpoint and
    // drop the live A -> B session.
    let mut a_to_c = tokio::process::Command::new(bin)
        .args(["--state-dir", host_a.path("").to_str().unwrap(), "dial", &id_c.to_string()])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    tokio::time::sleep(Duration::from_secs(9)).await;

    a_in.write_all(b"still-healthy\n").await.unwrap();
    a_in.flush().await.unwrap();
    line.clear();
    tokio::time::timeout(Duration::from_secs(5), a_out.read_line(&mut line))
        .await
        .expect("active A->B session must survive a stalled dial to an offline peer")
        .unwrap();
    assert_eq!(line, "still-healthy\n");

    let _ = a_to_c.kill().await;
    drop(a_in);
    let _ = tokio::time::timeout(Duration::from_secs(5), a_to_b.wait()).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn linux_member_cannot_dial_mac_or_other_linux() {
    let world = World::new().await;
    let mac = world.machine("mac", false);
    let linux1 = world.machine("linux1", false);
    let linux2 = world.machine("linux2", false);
    world.init_swarm(
        &mac,
        "mac",
        vec![
            MemberRecord { id: id(&linux1), label: "linux1".into(), role: Role::Member, serves: true, color: None },
            MemberRecord { id: id(&linux2), label: "linux2".into(), role: Role::Member, serves: true, color: None },
        ],
    );
    let log_bytes = swarm::serialize_log(&swarm::load_state_swarm(&mac).unwrap().unwrap().entries).unwrap();
    swarm::install_verified_log(&linux1, &log_bytes).unwrap();
    swarm::install_verified_log(&linux2, &log_bytes).unwrap();

    let linux2_marker = world.host(linux2.clone()).await;

    // 1. Admin (Mac) can still dial Linux destination host.
    let mut stream = dial::connect(mac.clone(), id(&linux2), &[], Duration::from_secs(10))
        .await
        .expect("admin Mac must be able to dial Linux destination");
    stream.send.write_all(b"hello-linux\n").await.unwrap();
    let mut buf = [0u8; 12];
    tokio::time::timeout(Duration::from_secs(5), stream.recv.read_exact(&mut buf))
        .await
        .expect("echo timeout")
        .unwrap();
    assert_eq!(&buf, b"hello-linux\n");
    assert!(linux2_marker.exists(), "Linux host should spawn mux proxy for admin Mac");
    stream.conn.close(0u32.into(), b"");
    stream.endpoint.close().await;
    drop(stream);
    let _ = std::fs::remove_file(&linux2_marker);

    // Now bring Mac online as a serving host for the unauthorized-dial checks.
    let mac_marker = world.host(mac.clone()).await;

    // 2. Linux (Role::Member) is rejected client-side by dial::connect against both Mac and Linux2.
    for target in [id(&mac), id(&linux2)] {
        let err = dial::connect(linux1.clone(), target, &[], Duration::from_secs(10))
            .await
            .err()
            .expect("Role::Member must be denied by dial::connect");
        assert!(
            matches!(&err, DialError::Denied(msg) if msg.contains("admin")),
            "expected admin role denial, got {err:?}"
        );
    }

    // 3. Even if a compromised Linux host bypasses dial.rs and connects directly via raw iroh
    //    using its node.key, serve_mux on both Mac and Linux2 must reject it with
    //    CLOSE_NOT_AUTHORIZED and never spawn mux.
    let raw_ep = endpoint::bind(&linux1, &[], Relay::Configured).await.unwrap();
    for (name, target_id, marker) in [
        ("mac", id(&mac), &mac_marker),
        ("linux2", id(&linux2), &linux2_marker),
    ] {
        let addr = EndpointAddr::new(target_id).with_relay_url(world.relay_url.clone());
        let conn = tokio::time::timeout(Duration::from_secs(10), raw_ep.connect(addr, MUX_ALPN))
            .await
            .unwrap()
            .unwrap();
        let (mut send, mut recv) = conn.open_bi().await.unwrap();
        send.write_all(b"compromised\n").await.unwrap();
        let _ = send.finish();
        let mut out = [0u8; 32];
        let res = tokio::time::timeout(Duration::from_secs(5), recv.read(&mut out))
            .await
            .expect("serve_mux must close unauthorized Role::Member stream promptly");
        match res {
            Ok(Some(n)) => panic!("{name} served {n} bytes to Role::Member"),
            Ok(None) | Err(_) => {}
        }
        tokio::time::timeout(Duration::from_secs(5), conn.closed())
            .await
            .expect("serve_mux must close unauthorized connection promptly");
        let closed = dial::closed_error(&conn);
        assert!(
            matches!(
                &closed,
                Some(DialError::Denied(msg)) if msg.contains("device not authorized")
            ),
            "{name} should reject Role::Member with CLOSE_NOT_AUTHORIZED, got {closed:?}"
        );
        assert!(
            !marker.exists(),
            "{name} must not spawn cterm-mux proxy for Role::Member"
        );
    }
    raw_ep.close().await;
}
