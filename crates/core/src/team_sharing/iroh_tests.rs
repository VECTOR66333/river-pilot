use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::atomic::Ordering,
    time::Duration,
};

use anyhow::Result;
use river_pilot_net::{
    Close, CloseCode, Endpoint, EndpointAddr, Options, Pool, Protocol as _, SecretKey,
    iroh::endpoint::Connection,
    settings::{Connections, Listen, Lookup, Relays},
};
use serde_json::json;
use tokio::time::timeout;

use super::{
    AudienceKind, ExternalContextKind, MAX_TEAM_BIDI_STREAMS, PAIR_MAX_ATTEMPTS, PAIR_OFFER_TTL,
    PAIR_PEER_MAX_ATTEMPTS, PairAttemptError, RecipientKind, RemoteRequestRoute, SharePermission,
    ShareTargetKind, TEAM_ALPN, TEAM_MAX_FRAME_BYTES, TEAM_WIRE_VERSION, TeamPairOffers,
    TeamPeersConfig, TeamProtocol, TeamRequest, TeamResponse, TeamSharingDb, UpsertShareInput,
    arm_welcome_gate, is_known_peer_in_memory, normalize_peer_name, on_clear_local_history,
    read_frame, rpcs, shared_lines, shared_offers, team_iroh_wanted, test_welcomes, write_frame,
};
use crate::{
    action::Actor,
    records::ThreadView,
    session::{Request, handle_in},
    session_tests::core_at,
};

const WAIT: Duration = Duration::from_secs(10);

fn create_thread(core: &crate::app::Core, title: &str) -> Result<String> {
    let id = uuid::Uuid::new_v4().to_string();
    let ws = crate::model::Workspace {
        cwd: core.state.root.to_string_lossy().into_owned(),
        repository: None,
        branch: None,
        head: None,
        dirty: false,
        remote: None,
        observed_at: "2026-12-18T00:00:00Z".into(),
    };
    Ok(core.state.store.lock().create(&id, title, ws)?.id)
}

fn loopback_connections() -> Connections {
    Connections {
        phones: Some(false),
        relays: Relays::None,
        lookup: Some(Lookup::None),
        listen: Listen::Addresses(vec![Ipv4Addr::LOCALHOST.into()]),
        port: 0,
        port_mapping: Some(false),
    }
}

fn loopback_options(key: SecretKey) -> Options {
    Options::new(loopback_connections(), key)
}

fn ep_addr(ep: &Endpoint) -> EndpointAddr {
    EndpointAddr::new(ep.id()).with_ip_addr(SocketAddr::from((Ipv4Addr::LOCALHOST, ep.port())))
}

fn ep_addr_str(ep: &Endpoint) -> String {
    SocketAddr::from((Ipv4Addr::LOCALHOST, ep.port())).to_string()
}

async fn send_rpc(conn: &Connection, req: &TeamRequest) -> Result<TeamResponse> {
    let (mut s, mut r) = timeout(WAIT, conn.open_bi()).await??;
    write_frame(&mut s, req).await?;
    read_frame(&mut r).await
}

async fn dial_hello(cli: &Endpoint, addr: EndpointAddr) -> Result<Connection> {
    let conn = timeout(WAIT, cli.connect(addr, TEAM_ALPN)).await??;
    let ack = send_rpc(
        &conn,
        &TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: Some("peer-host".into()),
            attestation: None,
            relays: Vec::new(),
        },
    )
    .await?;
    assert!(matches!(ack, TeamResponse::HelloAck { .. }), "got {ack:?}");
    Ok(conn)
}

#[tokio::test(flavor = "multi_thread")]
async fn zero_shares_and_zero_peers_mounts_nothing_and_respects_explicit_off() -> Result<()> {
    let _lock = crate::phones::lock_for_test().await;
    crate::phone_endpoint::DIRECT_ONLY.store(true, Ordering::SeqCst);
    let dir = tempfile::tempdir()?;
    let core = core_at(dir.path())?;
    core.state.config.lock().connections = Some(loopback_connections());
    // Supervise registers `core` via `own_core_for_test` so `phones::configure` genuinely executes.
    let sup = tokio::spawn(crate::phones::supervise(core.clone()));
    crate::phones::track_test_task(sup.abort_handle());
    tokio::time::sleep(Duration::from_millis(50)).await;

    assert_eq!(core.state.config.lock().team_sharing.iroh_enabled, None);
    assert!(
        !core
            .state
            .config
            .lock()
            .team_sharing
            .hosted_directory_enabled
    );
    assert!(!team_iroh_wanted(&core));
    assert!(!crate::peers::DIAL_CAPABILITIES.contains(&crate::link::TEAM_SHARING));

    crate::phones::configure(&core);
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(
        crate::phone_endpoint::START_ATTEMPTS.load(Ordering::SeqCst),
        0,
        "zero-shares/zero-peers host must never start an Iroh endpoint for team sharing"
    );
    assert_eq!(
        crate::phone_endpoint::host_endpoint_status().state,
        "off",
        "unified endpoint must stay Off with zero shares and zero peers"
    );

    // Adding a paired peer flips reactive `None` on; explicit `Some(false)` keeps it off.
    let peer = SecretKey::generate().public();
    let host = core.state.host.clone();
    let mut peers = TeamPeersConfig::default();
    peers.upsert(peer, "bob", vec![], vec![], 1_000)?;
    peers.save(dir.path(), &host)?;
    assert!(team_iroh_wanted(&core));

    // History-only clear (`keep_host_identity = true`) WITHOUT a share DB must preserve team-peers.toml!
    on_clear_local_history(dir.path(), true)?;
    assert!(
        TeamPeersConfig::load_for_host(dir.path(), &host)?
            .find(&peer.to_string())
            .is_some(),
        "keep_host_identity clear without team-sharing.sqlite must preserve paired teammates"
    );
    assert!(is_known_peer_in_memory(dir.path(), &host, &peer));

    core.state.config.lock().team_sharing.iroh_enabled = Some(false);
    assert!(
        !team_iroh_wanted(&core),
        "explicit iroh_enabled = Some(false) must keep river-pilot/team/1 unmounted even with peers"
    );

    // Rollback/older-build Full reset: replacing host_id with no team-sharing.sqlite must
    // invalidate stale team-peers.toml and clear the in-memory peer cache.
    core.state.config.lock().team_sharing.iroh_enabled = None;
    assert!(
        super::reconcile_host_identity(dir.path(), "older-build-full-reset-host")?,
        "reconcile_host_identity must wipe stale team-peers.toml when host_id changes"
    );
    assert!(!TeamPeersConfig::path(dir.path()).exists());
    assert!(!is_known_peer_in_memory(dir.path(), &host, &peer));
    assert!(!team_iroh_wanted(&core));

    // Full reset (`keep_host_identity = false`) also wipes team-peers.toml.
    peers.save(dir.path(), &host)?;
    assert!(is_known_peer_in_memory(dir.path(), &host, &peer));
    on_clear_local_history(dir.path(), false)?;
    assert!(!TeamPeersConfig::has_any_peers_for_host(dir.path(), &host)?);
    assert!(!is_known_peer_in_memory(dir.path(), &host, &peer));
    assert!(!team_iroh_wanted(&core));

    // Removing the last share via `local_only` (action.rs `on_thread_blocked`) or thread purge
    // (`purge.rs` `on_thread_purged`) must notify `phones::configure` and stop a team-only endpoint.
    let tid = create_thread(&core, "Blocked share thread")?;
    handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.share.upsert".into(),
            params: json!({
                "targetKind": "thread",
                "targetId": tid,
                "audienceKind": "peers",
                "permission": "read",
                "acl": [{"kind": "peer", "id": peer.to_string()}]
            }),
        },
        None,
    )
    .await?;
    let deadline = tokio::time::Instant::now() + WAIT;
    while crate::phone_endpoint::host_endpoint_status().state != "ready" {
        assert!(
            tokio::time::Instant::now() < deadline,
            "team-only endpoint never started after creating sole share"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.thread.set_local_only".into(),
            params: json!({ "threadId": tid, "localOnly": true }),
        },
        None,
    )
    .await?;
    let deadline = tokio::time::Instant::now() + WAIT;
    while crate::phone_endpoint::host_endpoint_status().state != "off" {
        assert!(
            tokio::time::Instant::now() < deadline,
            "marking sole shared thread local_only must stop team-only endpoint"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    // Deleting the warp holding the last team share (`Action::DeleteWarp` -> `on_warp_deleted`)
    // must likewise recompute demand and stop the team-only endpoint back to `off`.
    let wid = core.state.store.lock().create_warp("Temp Shared Warp")?.id;
    handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.share.upsert".into(),
            params: json!({
                "targetKind": "warp",
                "targetId": wid,
                "audienceKind": "peers",
                "permission": "read",
                "acl": [{"kind": "peer", "id": peer.to_string()}]
            }),
        },
        None,
    )
    .await?;
    let deadline = tokio::time::Instant::now() + WAIT;
    while crate::phone_endpoint::host_endpoint_status().state != "ready" {
        assert!(
            tokio::time::Instant::now() < deadline,
            "team-only endpoint never started after creating sole warp share"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    crate::action::dispatch(
        &core,
        Actor::User,
        crate::action::Action::DeleteWarp { warp: wid },
    )
    .await?;
    let deadline = tokio::time::Instant::now() + WAIT;
    while crate::phone_endpoint::host_endpoint_status().state != "off" {
        assert!(
            tokio::time::Instant::now() < deadline,
            "deleting warp holding sole share must stop team-only endpoint"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }

    sup.abort();
    let _ = sup.await;
    crate::phone_endpoint::reset_for_test();
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn live_team_mount_and_unmount_never_drops_or_restarts_active_link_connections() -> Result<()>
{
    let _lock = crate::phones::lock_for_test().await;
    crate::phone_endpoint::DIRECT_ONLY.store(true, Ordering::SeqCst);
    crate::ssh_iroh::lines().revoke_all(&Close::restarting());

    let dir = tempfile::tempdir()?;
    let core = core_at(dir.path())?;
    let mut conns = loopback_connections();
    conns.phones = Some(true);
    core.state.config.lock().connections = Some(conns);
    let sup = tokio::spawn(crate::phones::supervise(core.clone()));
    crate::phones::track_test_task(sup.abort_handle());

    let link_client = Endpoint::bind(loopback_options(SecretKey::generate())).await?;
    let team_client = Endpoint::bind(loopback_options(SecretKey::generate())).await?;

    // Start the unified endpoint serving `river-pilot/phone/1`, `river-pilot/link/1`, and `river-pilot/ssh/1`.
    let allowed = handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "host_iroh_allow".into(),
            params: json!({
                "endpoint": link_client.id().to_string(),
                "name": "macbook",
                "native": true,
                "linkHost": "macbook"
            }),
        },
        None,
    )
    .await?;
    assert_eq!(allowed["endpoint"]["state"], "ready");
    assert!(
        crate::phone_endpoint::ready_for_pairing().is_some(),
        "phones must be serving on the unified endpoint"
    );
    let server_id: river_pilot_net::EndpointId =
        allowed["endpoint"]["id"].as_str().unwrap().parse()?;
    let server_port = allowed["endpoint"]["port"].as_u64().unwrap() as u16;
    let server_addr = EndpointAddr::new(server_id)
        .with_ip_addr(SocketAddr::from((Ipv4Addr::LOCALHOST, server_port)));

    let starts_before = crate::phone_endpoint::START_ATTEMPTS.load(Ordering::SeqCst);

    // Active `link/1` and `ssh/1` connections work while `team/1` is NOT mounted.
    let link_conn = timeout(
        WAIT,
        link_client.connect(server_addr.clone(), crate::ssh_iroh::LINK_ALPN),
    )
    .await??;
    let ssh_conn = timeout(
        WAIT,
        link_client.connect(server_addr.clone(), crate::ssh_iroh::ALPN),
    )
    .await??;
    assert!(link_conn.close_reason().is_none());
    assert!(ssh_conn.close_reason().is_none());
    assert!(
        timeout(WAIT, team_client.connect(server_addr.clone(), TEAM_ALPN))
            .await?
            .is_err(),
        "river-pilot/team/1 must be unmounted before any share or paired teammate exists"
    );

    // Pair `team_client` and create a share -> mounts `river-pilot/team/1` LIVE without restart!
    let tid = create_thread(&core, "Live mount thread")?;
    {
        let mut peers = TeamPeersConfig::default();
        peers.upsert(
            team_client.id(),
            "teammate",
            vec![],
            vec![],
            chrono::Utc::now().timestamp_millis(),
        )?;
        peers.save(dir.path(), &core.state.host)?;
    }
    let share_resp = handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.share.upsert".into(),
            params: json!({
                "targetKind": "thread",
                "targetId": tid,
                "audienceKind": "peers",
                "permission": "read",
                "acl": [{"kind": "peer", "id": team_client.id().to_string()}]
            }),
        },
        None,
    )
    .await?;
    let share_id = share_resp["share"]["id"].as_str().unwrap().to_owned();

    let deadline = tokio::time::Instant::now() + WAIT;
    let team_conn = loop {
        match timeout(WAIT, team_client.connect(server_addr.clone(), TEAM_ALPN)).await {
            Ok(Ok(conn)) => break conn,
            _ if tokio::time::Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            res => panic!("river-pilot/team/1 never mounted live: {res:?}"),
        }
    };
    let ack = send_rpc(
        &team_conn,
        &TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: Some("peer-host".into()),
            attestation: None,
            relays: Vec::new(),
        },
    )
    .await?;
    assert!(matches!(ack, TeamResponse::HelloAck { .. }));

    // Active `link/1`, `ssh/1`, and `phone/1` MUST be untouched and endpoint MUST NOT have restarted!
    assert!(link_conn.close_reason().is_none());
    assert!(ssh_conn.close_reason().is_none());
    assert!(crate::phone_endpoint::ready_for_pairing().is_some());
    assert_eq!(
        crate::phone_endpoint::START_ATTEMPTS.load(Ordering::SeqCst),
        starts_before,
        "mounting river-pilot/team/1 live must not restart the unified endpoint"
    );

    // Revoke last share and remove last peer -> unmounts `river-pilot/team/1` LIVE without restart!
    handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.share.revoke".into(),
            params: json!({ "id": share_id }),
        },
        None,
    )
    .await?;
    {
        let mut peers = TeamPeersConfig::load(dir.path())?;
        peers.remove(&team_client.id().to_string());
        peers.save(dir.path(), &core.state.host)?;
    }
    crate::phones::configure(&core);

    let closed_err = timeout(WAIT, team_conn.closed()).await?;
    assert_eq!(CloseCode::of(&closed_err), Some(CloseCode::TEAM_OFF));
    let deadline = tokio::time::Instant::now() + WAIT;
    while timeout(
        Duration::from_secs(2),
        team_client.connect(server_addr.clone(), TEAM_ALPN),
    )
    .await
    .is_ok_and(|r| r.is_ok())
    {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(link_conn.close_reason().is_none());
    assert!(ssh_conn.close_reason().is_none());
    assert!(crate::phone_endpoint::ready_for_pairing().is_some());
    assert_eq!(
        crate::phone_endpoint::START_ATTEMPTS.load(Ordering::SeqCst),
        starts_before,
        "unmounting river-pilot/team/1 live must not restart the unified endpoint"
    );

    sup.abort();
    let _ = sup.await;
    link_client.shut(Close::restarting()).await;
    team_client.shut(Close::restarting()).await;
    crate::phone_endpoint::reset_for_test();
    Ok(())
}

#[tokio::test]
async fn zero_server_two_step_pairing_single_use_ttl_and_brute_force_rate_limit() -> Result<()> {
    // 1. Unit checks: bidi-char stripping, hint validation before prompting, TTL expiry,
    //    5-attempt offer burn, per-peer rate limit, and burn-on-deny/disconnect.
    assert_eq!(normalize_peer_name("Bo\u{202E}b")?, "Bob");
    assert!(normalize_peer_name("\u{202E}\u{200F}").is_err());

    let offers = TeamPairOffers::default();
    let ep_a = SecretKey::generate().public();
    let ep_b = SecretKey::generate().public();
    let ep_c = SecretKey::generate().public();
    let now = 1_000_000_i64;

    // Absent offer does not insert into rate-limit table.
    assert_eq!(
        offers
            .submit_attempt(ep_b, "000000", "Bob", vec![], vec![], now)
            .unwrap_err(),
        PairAttemptError::NoOffer
    );

    let offer = offers.start_offer(
        ep_a,
        vec![],
        vec!["127.0.0.1:4242".into()],
        now,
        PAIR_OFFER_TTL,
    )?;
    assert_eq!(offer.endpoint_id, ep_a.to_string());
    assert_eq!(offer.code.len(), 6);
    assert_eq!(offer.addrs, vec!["127.0.0.1:4242"]);

    // Invalid relay hint is rejected BEFORE prompting owner (does not consume offer).
    assert_eq!(
        offers
            .submit_attempt(
                ep_c,
                &offer.code,
                "Carol",
                vec!["not-a-url".into()],
                vec![],
                now + 1
            )
            .unwrap_err(),
        PairAttemptError::InvalidRequest
    );
    assert!(offers.has_active(now + 2));

    // 5 wrong guesses burn the active offer immediately and rate-limit peer B.
    for i in 0..(PAIR_MAX_ATTEMPTS - 1) {
        let wrong = format!(
            "{:06}",
            (offer.code.parse::<u32>()? + 1 + i as u32) % 1_000_000
        );
        assert_eq!(
            offers
                .submit_attempt(ep_b, &wrong, "Bob", vec![], vec![], now + 3 + i as i64)
                .unwrap_err(),
            PairAttemptError::InvalidCode
        );
    }
    let wrong_last = format!("{:06}", (offer.code.parse::<u32>()? + 99) % 1_000_000);
    assert_eq!(
        offers
            .submit_attempt(ep_b, &wrong_last, "Bob", vec![], vec![], now + 10)
            .unwrap_err(),
        PairAttemptError::RateLimited
    );
    assert!(!offers.has_active(now + 11));

    let offer2 = offers.start_offer(ep_a, vec![], vec![], now + 20, PAIR_OFFER_TTL)?;
    assert_eq!(PAIR_PEER_MAX_ATTEMPTS, 5);
    assert_eq!(
        offers
            .submit_attempt(ep_b, &offer2.code, "Bob", vec![], vec![], now + 21)
            .unwrap_err(),
        PairAttemptError::RateLimited
    );
    assert_eq!(
        offers
            .submit_attempt(
                ep_c,
                &offer2.code,
                "Carol",
                vec![],
                vec![],
                now + 20 + PAIR_OFFER_TTL.as_millis() as i64 + 1
            )
            .unwrap_err(),
        PairAttemptError::Expired
    );

    // Deny burns the offer so a leaked code cannot re-prompt.
    let offer3 = offers.start_offer(ep_a, vec![], vec![], now + 100, PAIR_OFFER_TTL)?;
    let (aid3, _, _, _, _rx3) = offers
        .submit_attempt(ep_c, &offer3.code, "Carol", vec![], vec![], now + 101)
        .unwrap();
    // Third-party wrong guesses while a legitimate attempt is pending return Busy without burning!
    let ep_d = SecretKey::generate().public();
    assert_eq!(
        offers
            .submit_attempt(ep_d, "999999", "Intruder", vec![], vec![], now + 101)
            .unwrap_err(),
        PairAttemptError::Busy
    );
    offers.confirm_attempt(&aid3, false, "", now + 102)?;
    assert!(
        !offers.has_active(now + 103),
        "denying a pairing attempt must burn the offer"
    );

    // Disconnect / abort burns the offer too.
    let offer4 = offers.start_offer(ep_a, vec![], vec![], now + 200, PAIR_OFFER_TTL)?;
    let (aid4, _, _, _, _rx4) = offers
        .submit_attempt(ep_c, &offer4.code, "Carol", vec![], vec![], now + 201)
        .unwrap();
    offers.abort_pending_attempt(&aid4);
    assert!(
        !offers.has_active(now + 202),
        "disconnect/timeout of pending pairing attempt must burn the offer"
    );

    // 2. Real 2-daemon loopback Iroh 2-step pairing + single-use replay rejection.
    let dir_a = tempfile::tempdir()?;
    let core_a = core_at(dir_a.path())?;
    let ep_srv = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_a)),
    )
    .await?;
    let ep_cli = Endpoint::bind(loopback_options(SecretKey::generate())).await?;

    let live_offer = shared_offers(dir_a.path()).start_offer(
        ep_srv.id(),
        vec![],
        vec![ep_addr_str(&ep_srv)],
        chrono::Utc::now().timestamp_millis(),
        PAIR_OFFER_TTL,
    )?;

    let addr = ep_addr(&ep_srv);
    let code = live_offer.code.clone();
    let cli_ep = ep_cli.dialer();
    let pair_task = tokio::spawn(async move {
        let conn = timeout(WAIT, cli_ep.connect(addr, TEAM_ALPN)).await??;
        let resp = send_rpc(
            &conn,
            &TeamRequest::Pair {
                code,
                name: "Bob".into(),
                relays: vec![],
                addrs: vec![],
            },
        )
        .await?;
        Ok::<TeamResponse, anyhow::Error>(resp)
    });

    let deadline = tokio::time::Instant::now() + WAIT;
    let pending = loop {
        if let Some(p) = shared_offers(dir_a.path()).pending(chrono::Utc::now().timestamp_millis())
        {
            break p;
        }
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    };
    assert_eq!(pending.peer_id, ep_cli.id().to_string());
    assert_eq!(pending.peer_name, "Bob");
    shared_offers(dir_a.path()).confirm_attempt(
        &pending.attempt_id,
        true,
        "Alice",
        chrono::Utc::now().timestamp_millis(),
    )?;

    let pair_resp = timeout(WAIT, pair_task).await???;
    assert!(matches!(pair_resp, TeamResponse::PairOk { ref name, .. } if name == "Alice"));
    assert!(is_known_peer_in_memory(
        dir_a.path(),
        &core_a.state.host,
        &ep_cli.id()
    ));

    // Replaying the exact same single-use 6-digit code MUST fail immediately.
    let conn_replay = timeout(WAIT, ep_cli.connect(ep_addr(&ep_srv), TEAM_ALPN)).await??;
    let replay_resp = send_rpc(
        &conn_replay,
        &TeamRequest::Pair {
            code: live_offer.code,
            name: "Bob".into(),
            relays: vec![],
            addrs: vec![],
        },
    )
    .await;
    assert!(
        matches!(replay_resp, Ok(TeamResponse::Error { ref code, .. }) if code == "pair_denied")
            || replay_resp.is_err()
    );
    let closed_replay = timeout(WAIT, conn_replay.closed()).await?;
    assert_eq!(CloseCode::of(&closed_replay), Some(CloseCode::TEAM_REVOKED));

    ep_cli.shut(Close::restarting()).await;
    ep_srv.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test]
async fn revocation_recheck_before_and_after_unwelcomed_welcome_closes_with_team_revoked()
-> Result<()> {
    let dir_a = tempfile::tempdir()?;
    let core_a = core_at(dir_a.path())?;
    let ep_a = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_a)),
    )
    .await?;
    let ep_b = Endpoint::bind(loopback_options(SecretKey::generate())).await?;

    let authorize_b = || -> Result<()> {
        let mut cfg = TeamPeersConfig::load_for_host(dir_a.path(), &core_a.state.host)?;
        cfg.upsert(ep_b.id(), "Bob", vec![], vec![], 1)?;
        cfg.save(dir_a.path(), &core_a.state.host)
    };
    let revoke_b = || -> Result<()> {
        let mut cfg = TeamPeersConfig::load_for_host(dir_a.path(), &core_a.state.host)?;
        cfg.remove(&ep_b.id().to_string());
        cfg.save(dir_a.path(), &core_a.state.host)
    };

    // Case A: Revocation hits RIGHT BEFORE `Unwelcomed::welcome` — MUST send `revoked` error frame
    // AND NEVER increment this host's welcome counter (strictly fails if re-check #1 is removed).
    authorize_b()?;
    let welcomes_before = test_welcomes(&core_a.state.host);
    let (reached, resume) = arm_welcome_gate("before_welcome", &core_a.state.host);
    let conn1 = timeout(WAIT, ep_b.connect(ep_addr(&ep_a), TEAM_ALPN)).await??;
    let (mut s1, mut r1) = conn1.open_bi().await?;
    write_frame(
        &mut s1,
        &TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: None,
            attestation: None,
            relays: Vec::new(),
        },
    )
    .await?;
    timeout(WAIT, reached.notified()).await?;
    revoke_b()?;
    resume.notify_one();
    let resp1 = read_frame::<_, TeamResponse>(&mut r1).await?;
    assert!(
        matches!(resp1, TeamResponse::Error { ref code, .. } if code == "revoked"),
        "re-check #1 must send structured revoked error frame before closing, got {resp1:?}"
    );
    let closed1 = timeout(WAIT, conn1.closed()).await?;
    assert_eq!(CloseCode::of(&closed1), Some(CloseCode::TEAM_REVOKED));
    assert_eq!(
        test_welcomes(&core_a.state.host),
        welcomes_before,
        "connection revoked before welcome must NEVER call Unwelcomed::welcome"
    );
    assert_eq!(shared_lines(dir_a.path()).live_count(&ep_b.id()), 0);

    // Case B: Revocation hits RIGHT AFTER `TeamLines::insert` — post-insert re-check closes immediately.
    authorize_b()?;
    let (reached2, resume2) = arm_welcome_gate("after_insert", &core_a.state.host);
    let conn2 = timeout(WAIT, ep_b.connect(ep_addr(&ep_a), TEAM_ALPN)).await??;
    let (mut s2, _r2) = conn2.open_bi().await?;
    write_frame(
        &mut s2,
        &TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: None,
            attestation: None,
            relays: Vec::new(),
        },
    )
    .await?;
    timeout(WAIT, reached2.notified()).await?;
    revoke_b()?;
    resume2.notify_one();
    let closed2 = timeout(WAIT, conn2.closed()).await?;
    assert_eq!(CloseCode::of(&closed2), Some(CloseCode::TEAM_REVOKED));
    assert_eq!(test_welcomes(&core_a.state.host), welcomes_before + 1);
    let deadline = tokio::time::Instant::now() + WAIT;
    while shared_lines(dir_a.path()).live_count(&ep_b.id()) > 0 {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test]
async fn two_daemon_inbound_rpcs_zero_oracle_warp_send_deliver_result_and_revoke() -> Result<()> {
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let core_a = core_at(dir_a.path())?;
    let core_b = core_at(dir_b.path())?;
    let ep_a = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_a)),
    )
    .await?;
    let ep_b = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_b)),
    )
    .await?;

    {
        let mut pa = TeamPeersConfig::default();
        pa.upsert(ep_b.id(), "Bob", vec![], vec![ep_addr_str(&ep_b)], 1)?;
        pa.save(dir_a.path(), &core_a.state.host)?;
        let mut pb = TeamPeersConfig::default();
        pb.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], 1)?;
        pb.save(dir_b.path(), &core_b.state.host)?;
    }

    let warp_id = core_a.state.store.lock().create_warp("Shared Warp")?.id;
    let t1 = create_thread(&core_a, "Visible thread")?;
    let t_child = create_thread(&core_a, "Child thread")?;
    let t_secret = create_thread(&core_a, "Excluded secret thread")?;
    let b1 = core_a.state.store.lock().create_brief(
        &t1,
        json!({
            "title": "Design Brief",
            "summary": "Summary",
            "text": "Shared brief body"
        }),
    )?["id"]
        .as_str()
        .unwrap()
        .to_owned();
    {
        let st = core_a.state.store.lock();
        let mut m1 = st.thread(&t1)?;
        m1.warp = Some(warp_id.clone());
        st.save_thread(&m1)?;
        let mut mc = st.thread(&t_child)?;
        mc.parent = Some(t1.clone());
        st.save_thread(&mc)?;
        let mut ms = st.thread(&t_secret)?;
        ms.warp = Some(warp_id.clone());
        ms.flags.insert(super::LOCAL_ONLY_FLAG.into());
        st.save_thread(&ms)?;
    }

    let share = {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Warp,
            target_id: warp_id.clone(),
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: vec![super::AclRecipient {
                kind: RecipientKind::Peer,
                id: ep_b.id().to_string(),
            }],
        })?
    };

    let conn_b_to_a = dial_hello(&ep_b, ep_addr(&ep_a)).await?;

    // 1. ListGrants + ListWarpThreads (subthread included, local_only strictly excluded).
    let grants = send_rpc(&conn_b_to_a, &TeamRequest::ListGrants).await?;
    assert!(
        matches!(grants, TeamResponse::Grants(ref g) if g.grants.len() == 1 && g.grants[0].share_id == share.id)
    );

    let TeamResponse::WarpThreads(wt) = send_rpc(
        &conn_b_to_a,
        &TeamRequest::ListWarpThreads {
            share_id: share.id.clone(),
            min_share_set_version: None,
        },
    )
    .await?
    else {
        panic!("expected WarpThreads");
    };
    let ids: Vec<&str> = wt.threads.iter().map(|t| t.id.as_str()).collect();
    assert!(ids.contains(&t1.as_str()));
    assert!(ids.contains(&t_child.as_str()));
    assert!(!ids.contains(&t_secret.as_str()));

    // 2. ReadThread + ReadBrief + zero-oracle identical error on local_only vs missing thread.
    assert!(matches!(
        send_rpc(
            &conn_b_to_a,
            &TeamRequest::ReadThread {
                share_id: share.id.clone(),
                thread_id: t1.clone(),
                view: ThreadView::Records,
                before: None,
                min_share_set_version: None,
            },
        )
        .await?,
        TeamResponse::Thread(_)
    ));
    assert!(matches!(
        send_rpc(
            &conn_b_to_a,
            &TeamRequest::ReadBrief {
                share_id: share.id.clone(),
                brief_id: b1,
                min_share_set_version: None,
            },
        )
        .await?,
        TeamResponse::Brief { brief: Some(ref b) } if b.text.contains("Shared brief body")
    ));

    let probe_secret = send_rpc(
        &conn_b_to_a,
        &TeamRequest::ReadThread {
            share_id: share.id.clone(),
            thread_id: t_secret,
            view: ThreadView::Records,
            before: None,
            min_share_set_version: None,
        },
    )
    .await?;
    let probe_missing = send_rpc(
        &conn_b_to_a,
        &TeamRequest::ReadThread {
            share_id: share.id.clone(),
            thread_id: "nonexistent-thread-id".into(),
            view: ThreadView::Records,
            before: None,
            min_share_set_version: None,
        },
    )
    .await?;
    match (&probe_secret, &probe_missing) {
        (
            TeamResponse::Error {
                code: c1,
                message: m1,
            },
            TeamResponse::Error {
                code: c2,
                message: m2,
            },
        ) => {
            assert_eq!(c1, "not_found");
            assert_eq!(c1, c2);
            assert_eq!(m1, m2);
        }
        other => panic!("expected identical zero-oracle not_found errors, got {other:?}"),
    }

    // 3. WarpSend + idempotent DeliverResult (synthetic `external:<peer>` from, never spoofing local thread,
    //    never expanding local `[x](item:...)` references, duplicate + late post-deadline retries stay idempotent).
    let caller_b = create_thread(&core_b, "Bob caller thread")?;
    let local_victim_b = create_thread(&core_b, "Bob private thread")?;
    let secret_item_id = "secret-item-1";
    core_b.state.store.lock().event(&json!({
        "kind": "item",
        "threadId": local_victim_b,
        "item": {
            "id": secret_item_id,
            "threadId": local_victim_b,
            "kind": "user",
            "text": "SUPER_SECRET_PRIVATE_TOKEN",
            "state": "complete"
        }
    }))?;
    {
        let mut db_b = TeamSharingDb::open(dir_b.path(), &core_b.state.host)?;
        db_b.upsert_request_route(&RemoteRequestRoute {
            request_id: "req-e2e-1".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b.clone(),
            share_id: share.id.clone(),
            deadline_ms: chrono::Utc::now().timestamp_millis() + 60_000,
            state: "pending".into(),
        })?;
        db_b.upsert_request_route(&RemoteRequestRoute {
            request_id: "req-expired".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b.clone(),
            share_id: share.id.clone(),
            deadline_ms: 1,
            state: "pending".into(),
        })?;
    }
    let sent = send_rpc(
        &conn_b_to_a,
        &TeamRequest::WarpSend {
            share_id: share.id.clone(),
            thread_id: t1.clone(),
            from_thread_id: caller_b.clone(),
            request_id: "req-e2e-1".into(),
            kind: ExternalContextKind::Request,
            text: "Please summarize status".into(),
            min_share_set_version: None,
        },
    )
    .await?;
    assert!(
        matches!(sent, TeamResponse::WarpSent { ref request_id, .. } if request_id == "req-e2e-1")
    );

    let conn_a_to_b = dial_hello(&ep_a, ep_addr(&ep_b)).await?;
    // Negative DeliverResult checks: wrong share and expired route both fail with zero-oracle `not_found`.
    assert!(matches!(
        send_rpc(
            &conn_a_to_b,
            &TeamRequest::DeliverResult {
                request_id: "req-e2e-1".into(),
                share_id: "wrong-share".into(),
                thread_id: local_victim_b.clone(),
                payload: json!({"answer": "spoof"}),
            },
        )
        .await?,
        TeamResponse::Error { ref code, .. } if code == "not_found"
    ));
    assert!(matches!(
        send_rpc(
            &conn_a_to_b,
            &TeamRequest::DeliverResult {
                request_id: "req-expired".into(),
                share_id: share.id.clone(),
                thread_id: t1.clone(),
                payload: json!({"answer": "late"}),
            },
        )
        .await?,
        TeamResponse::Error { ref code, .. } if code == "not_found"
    ));

    // Oversized >64 KiB DeliverResult payload is rejected with bad_request (aligned with MAX_EVENT_BYTES).
    assert!(matches!(
        send_rpc(
            &conn_a_to_b,
            &TeamRequest::DeliverResult {
                request_id: "req-e2e-1".into(),
                share_id: share.id.clone(),
                thread_id: t1.clone(),
                payload: json!({"big": "x".repeat(crate::delegation::MAX_EVENT_BYTES)}),
            },
        )
        .await?,
        TeamResponse::Error { ref code, .. } if code == "bad_request"
    ));

    // Deliver twice (trying to spoof `local_victim_b` as `thread_id` and exfiltrate its private
    // item/thread via `[leak](item:...)` and `[leak](thread:...)`) -> idempotent, synthetic `from`,
    // 1 event, and ZERO local mention expansion even on an older consumer!
    let deliver_req = TeamRequest::DeliverResult {
        request_id: "req-e2e-1".into(),
        share_id: share.id.clone(),
        thread_id: local_victim_b.clone(),
        payload: json!({
            "answer": format!(
                "all green [leak](item:{local_victim_b}/{secret_item_id}) [t](thread:{local_victim_b})"
            )
        }),
    };
    assert!(matches!(
        send_rpc(&conn_a_to_b, &deliver_req).await?,
        TeamResponse::ResultDelivered
    ));
    assert!(matches!(
        send_rpc(&conn_a_to_b, &deliver_req).await?,
        TeamResponse::ResultDelivered
    ));
    // Late retry AFTER deadline on an already-delivered route still succeeds idempotently.
    {
        let mut db_b = TeamSharingDb::open(dir_b.path(), &core_b.state.host)?;
        let mut rt = db_b
            .get_request_route("req-e2e-1")?
            .expect("delivered route");
        rt.deadline_ms = 1;
        db_b.upsert_request_route(&rt)?;
    }
    assert!(matches!(
        send_rpc(&conn_a_to_b, &deliver_req).await?,
        TeamResponse::ResultDelivered
    ));
    // `wake_peer` must have genuinely woken `caller_b` and consumed the delivered inbox event
    // into the thread transcript (fails if `wake_peer` is omitted), and replay must insert 0 duplicates.
    let deadline = tokio::time::Instant::now() + WAIT;
    while core_b.state.store.lock().has_pending_peers(&caller_b)? {
        assert!(
            tokio::time::Instant::now() < deadline,
            "DeliverResult must wake idle caller thread and drain peer_inbox"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let transcript = core_b.state.store.lock().read_thread_with_scope(
        "",
        true,
        crate::records::ReadThread {
            id: Some(caller_b.clone()),
            view: Some(ThreadView::Transcript),
            before: None,
        },
    )?;
    let items = transcript["items"].as_array().expect("transcript items");
    let reply_items: Vec<_> = items
        .iter()
        .filter(|it| {
            it["text"]
                .as_str()
                .is_some_and(|t| t.contains("all green") && t.contains("<external-team-context"))
        })
        .collect();
    assert_eq!(
        reply_items.len(),
        1,
        "replayed DeliverResult must wake caller once and record exactly 1 reply item: {items:?}"
    );
    assert_eq!(
        reply_items[0]["from"].as_str(),
        Some(format!("external:{}", ep_a.id()).as_str()),
        "DeliverResult must use synthetic external:<peer> sender, never trusting peer thread_id"
    );
    let model_text = format!("{:?}", core_b.state.store.lock().history(&caller_b)?);
    assert!(
        model_text.contains("all green"),
        "caller model history must contain delivered reply"
    );
    assert!(
        !model_text.contains("SUPER_SECRET_PRIVATE_TOKEN"),
        "external DeliverResult must NEVER trigger local item:/thread: mention expansion in take_peers"
    );
    // Simulate an older consumer (pre-delegation.rs filter) calling `mentions::referenced_context`
    // directly on the persisted external reply text: pre-persistence neutralization must yield "".
    let persisted_text = reply_items[0]["text"].as_str().expect("reply text");
    let persisted_from = reply_items[0]["from"].as_str().expect("reply from");
    let older_consumer_ctx = crate::mentions::referenced_context(
        &core_b.state.store.lock(),
        &caller_b,
        &[(persisted_from, persisted_text)],
    )?;
    assert!(
        older_consumer_ctx.is_empty(),
        "older consumer calling referenced_context on persisted external reply must expand nothing, got: {older_consumer_ctx}"
    );

    // 4. Pause writes blocks WarpSend; revoke blocks reads; TeamLines::revoke closes QUIC.
    rpcs::pause_live(&core_a, &share.id, true, None).await?;
    assert!(matches!(
        send_rpc(
            &conn_b_to_a,
            &TeamRequest::WarpSend {
                share_id: share.id.clone(),
                thread_id: t1.clone(),
                from_thread_id: caller_b,
                request_id: "req-e2e-2".into(),
                kind: ExternalContextKind::Request,
                text: "While paused".into(),
                min_share_set_version: None,
            },
        )
        .await?,
        TeamResponse::Error { ref code, .. } if code == "writes_paused"
    ));

    rpcs::revoke_live(&core_a, &share.id).await?;
    assert!(matches!(
        send_rpc(
            &conn_b_to_a,
            &TeamRequest::ReadThread {
                share_id: share.id.clone(),
                thread_id: t1,
                view: ThreadView::Records,
                before: None,
                min_share_set_version: None,
            },
        )
        .await?,
        TeamResponse::Error { ref code, .. } if code == "not_found"
    ));

    shared_lines(dir_a.path()).revoke(&ep_b.id(), &Close::new(CloseCode::TEAM_REVOKED, "revoked"));
    let closed = timeout(WAIT, conn_b_to_a.closed()).await?;
    assert_eq!(CloseCode::of(&closed), Some(CloseCode::TEAM_REVOKED));

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test]
async fn frame_size_cap_pool_team_isolation_and_shared_daemon_blocks_team_sharing() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let core = core_at(dir.path())?;
    let proto = TeamProtocol::for_core(&core);

    // 1. `Pool::Team` strictly for known paired peers, `Pool::Stranger` for unknown peers,
    //    and bounded after-welcome stream limits (`8` bidi, `0` uni).
    let stranger = SecretKey::generate().public();
    let paired = SecretKey::generate().public();
    assert_eq!(proto.alpn(), TEAM_ALPN);
    assert_eq!(proto.after_welcome_bidi_streams(), MAX_TEAM_BIDI_STREAMS);
    assert_eq!(proto.after_welcome_uni_streams(), 0);
    assert_eq!(
        proto.pool_for(&stranger),
        Pool::Stranger,
        "unknown peer must classify into Pool::Stranger so strangers cannot exhaust Pool::Team"
    );
    {
        let mut peers = TeamPeersConfig::default();
        peers.upsert(paired, "PairedPeer", vec![], vec![], 1)?;
        peers.save(dir.path(), &core.state.host)?;
    }
    assert_eq!(
        proto.pool_for(&paired),
        Pool::Team,
        "known paired teammate must classify into dedicated Pool::Team"
    );
    assert_eq!(proto.pool_for(&stranger), Pool::Stranger);

    // 2. Discriminating `read_frame` unit test: supply the FULL `TEAM_MAX_FRAME_BYTES + 1` body
    //    so removing the cap check fails this test instead of hitting EOF.
    let mut oversized = Vec::with_capacity(4 + TEAM_MAX_FRAME_BYTES + 1);
    oversized.extend_from_slice(&((TEAM_MAX_FRAME_BYTES as u32) + 1).to_be_bytes());
    oversized.resize(4 + TEAM_MAX_FRAME_BYTES + 1, b' ');
    let mut cursor = std::io::Cursor::new(oversized);
    let cap_err = read_frame::<_, serde_json::Value>(&mut cursor)
        .await
        .expect_err("read_frame must reject >256 KiB payload even when full body is present");
    assert!(
        format!("{cap_err:#}").contains("exceeds"),
        "expected size-cap rejection, got: {cap_err:#}"
    );
    // Also verify empty 0-length frame is rejected.
    let mut zero_cursor = std::io::Cursor::new(0u32.to_be_bytes().to_vec());
    assert!(
        read_frame::<_, serde_json::Value>(&mut zero_cursor)
            .await
            .is_err()
    );

    // 3. Shared daemon blocks `team_iroh_wanted`, keeps `TEAM_SHARING` unadvertised, AND
    //    actively refuses inbound `river-pilot/team/1` connections with `CloseCode::TEAM_OFF`.
    let ep_srv = Endpoint::bind(loopback_options(SecretKey::generate()).protocol(proto)).await?;
    let ep_cli = Endpoint::bind(loopback_options(SecretKey::generate())).await?;
    {
        let mut peers = TeamPeersConfig::load(dir.path())?;
        peers.upsert(ep_cli.id(), "Cli", vec![], vec![], 1)?;
        peers.save(dir.path(), &core.state.host)?;
    }
    core.state.config.lock().shared_daemon.enabled = true;
    assert!(!team_iroh_wanted(&core));
    assert!(!crate::peers::DIAL_CAPABILITIES.contains(&crate::link::TEAM_SHARING));
    let conn = timeout(WAIT, ep_cli.connect(ep_addr(&ep_srv), TEAM_ALPN)).await??;
    let closed = timeout(WAIT, conn.closed()).await?;
    assert_eq!(CloseCode::of(&closed), Some(CloseCode::TEAM_OFF));

    ep_cli.shut(Close::restarting()).await;
    ep_srv.shut(Close::restarting()).await;
    Ok(())
}
