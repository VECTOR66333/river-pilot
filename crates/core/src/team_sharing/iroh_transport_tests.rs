use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::{Arc, atomic::Ordering},
    time::Duration,
};

use anyhow::Result;
use river_pilot_net::{
    Close, Endpoint, Options, SecretKey,
    settings::{Connections, Listen, Lookup, Relays},
};
use serde_json::json;
use tokio::time::timeout;

use super::{
    AudienceKind, IrohTeamTransport, PAIR_OFFER_TTL, RecipientKind, RemoteRoute, SharePermission,
    ShareTargetKind, TEAM_ALPN, TEAM_MAX_FRAME_BYTES, TEAM_WIRE_VERSION, TeamPeersConfig,
    TeamProtocol, TeamRequest, TeamResponse, TeamSharingDb, UpsertShareInput, arm_welcome_gate,
    iroh_protocol::read_frame_with_header_timeout,
    iroh_transport::{
        arm_before_deliver_send_gate, arm_before_reconcile_finish_gate, flush_reply_outbox_with,
        parse_pair_uri, request_outbox_reconcile,
    },
    map_remote_error, oss_namespace, read_frame, reset_metrics, rpcs, set_external_transport,
    shared_metrics, shared_offers, try_read_ext_brief, try_read_ext_thread, try_send_ext_warp,
    write_frame,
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
        observed_at: "2026-12-19T00:00:00Z".into(),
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

fn ep_addr_str(ep: &Endpoint) -> String {
    SocketAddr::from((Ipv4Addr::LOCALHOST, ep.port())).to_string()
}

#[tokio::test]
async fn two_daemon_oss_discovery_briefs_ambiguity_message_and_request_gate() -> Result<()> {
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
    let now = chrono::Utc::now().timestamp_millis();
    let peer_c = SecretKey::generate().public();
    {
        let mut cfg_a = TeamPeersConfig::default();
        cfg_a.upsert(ep_b.id(), "Bob", vec![], vec![ep_addr_str(&ep_b)], now)?;
        cfg_a.save(dir_a.path(), &core_a.state.host)?;
        let mut cfg_b = TeamPeersConfig::default();
        cfg_b.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], now)?;
        cfg_b.upsert(
            peer_c,
            "OfflineCarol",
            vec![],
            vec!["127.0.0.1:1".into()],
            now,
        )?;
        cfg_b.save(dir_b.path(), &core_b.state.host)?;
        TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_remote_route(
            &RemoteRoute {
                namespace: oss_namespace(&peer_c.to_string()),
                root_share_id: "carol-share".into(),
                version: 1,
                object_kind: "thread".into(),
                object_id: "carol-thread".into(),
                owner_id: peer_c.to_string(),
                host_id: "carol-host".into(),
                expires_at_ms: now + 600_000,
            },
        )?;
    }

    let dialer_b = ep_b.dialer();
    let transport_b = IrohTeamTransport::new(
        dir_b.path().to_path_buf(),
        core_b.state.host.clone(),
        Arc::new(move || Some(dialer_b.clone())),
    );
    set_external_transport(Some(core_b.state.host.clone()), Some(transport_b.clone()));

    // Daemon A shares a warp (visible thread T1 + child T_child + local_only T_secret + brief B1)
    // AND a standalone Thread share (`t_root` with descendant `t_desc`) to verify thread-share descendant discovery.
    let warp_id = core_a.state.store.lock().create_warp("OSS Shared Warp")?.id;
    let t1 = create_thread(&core_a, "Visible thread")?;
    let t_child = create_thread(&core_a, "Child thread")?;
    let t_secret = create_thread(&core_a, "Secret local_only")?;
    let t_root = create_thread(&core_a, "Shared parent thread")?;
    let t_desc = create_thread(&core_a, "Thread-share child")?;
    let b1 = core_a.state.store.lock().create_brief(
        &t1,
        json!({ "title": "Brief", "summary": "Sum", "text": "Brief content over transport" }),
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
        let mut md = st.thread(&t_desc)?;
        md.parent = Some(t_root.clone());
        st.save_thread(&md)?;
    }
    let (share, thread_share) = {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        let s1 = db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Warp,
            target_id: warp_id,
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: vec![super::AclRecipient {
                kind: RecipientKind::Peer,
                id: ep_b.id().to_string(),
            }],
        })?;
        let s2 = db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: t_root.clone(),
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: vec![super::AclRecipient {
                kind: RecipientKind::Peer,
                id: ep_b.id().to_string(),
            }],
        })?;
        (s1, s2)
    };

    // 1. `list_grants_across_peers`: discovers Alice's warp + T1 + T_child AND Thread-share
    //    `t_root` + descendant `t_desc`, excludes T_secret, populates `member_threads`,
    //    reports OfflineCarol with fixed safe reason, and preserves Carol's existing route!
    let report = transport_b.list_grants_across_peers().await?;
    assert_eq!(report.grants.len(), 2);
    assert!(report.grants.iter().any(|g| g.share_id == share.id));
    assert!(report.grants.iter().any(|g| g.share_id == thread_share.id));
    let warp_members = report
        .member_threads
        .get(&(ep_a.id().to_string(), share.id.clone()))
        .expect("warp member_threads exposed");
    assert!(warp_members.iter().any(|t| t.id == t1));
    assert!(warp_members.iter().any(|t| t.id == t_child));
    let thread_members = report
        .member_threads
        .get(&(ep_a.id().to_string(), thread_share.id.clone()))
        .expect("thread-share descendant threads exposed");
    assert!(thread_members.iter().any(|t| t.id == t_desc));
    assert_eq!(report.unreachable.len(), 1);
    assert_eq!(report.unreachable[0].peer_id, peer_c.to_string());
    assert_eq!(report.unreachable[0].error, "Teammate unreachable");

    let db_b = TeamSharingDb::open_if_exists_read_only(dir_b.path())?.expect("routes db");
    assert!(
        !db_b
            .active_remote_routes("thread", "carol-thread", now)?
            .is_empty()
    );
    assert!(
        !db_b
            .active_remote_routes("thread", &t_child, now)?
            .is_empty()
    );
    assert!(
        !db_b
            .active_remote_routes("thread", &t_desc, now)?
            .is_empty(),
        "descendant of Thread share must be discovered and cached"
    );
    assert!(
        db_b.active_remote_routes("thread", &t_secret, now)?
            .is_empty()
    );

    // 2. Descendant of Thread share (`t_desc`) is directly readable via `try_read_ext_thread`!
    let caller_b = create_thread(&core_b, "Bob caller")?;
    let desc_read = try_read_ext_thread(
        &core_b,
        &caller_b,
        &t_desc,
        &crate::records::ReadThread {
            id: Some(t_desc.clone()),
            view: Some(ThreadView::Records),
            before: None,
        },
    )
    .await?
    .expect("descendant of Thread share resolved");
    assert!(
        desc_read["context"]
            .as_str()
            .unwrap()
            .contains("<external-team-context")
    );

    // Non-`oss:` route must NOT fall back to `IrohTeamTransport` even when peers exist!
    {
        set_external_transport(Some(core_b.state.host.clone()), None);
        TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_remote_route(
            &RemoteRoute {
                namespace: "tailnet-other".into(),
                root_share_id: "tn-share".into(),
                version: 1,
                object_kind: "thread".into(),
                object_id: "tn-thread-only".into(),
                owner_id: ep_a.id().to_string(),
                host_id: "tn-host".into(),
                expires_at_ms: now + 600_000,
            },
        )?;
        let non_oss_err = try_read_ext_thread(
            &core_b,
            &caller_b,
            "tn-thread-only",
            &crate::records::ReadThread {
                id: Some("tn-thread-only".into()),
                view: Some(ThreadView::Records),
                before: None,
            },
        )
        .await
        .expect_err("non-oss route must not fall back to IrohTeamTransport");
        assert!(format!("{non_oss_err:#}").contains("No external transport"));
        set_external_transport(Some(core_b.state.host.clone()), Some(transport_b.clone()));
    }

    // `PairJoinGuard` keeps `has_active` true with zero active offers and releases cleanly on drop.
    {
        let offers = shared_offers(dir_b.path());
        assert!(!offers.has_active(now));
        let guard = offers.begin_join();
        assert!(offers.has_active(now));
        drop(guard);
        assert!(!offers.has_active(now));
    }

    // 3. Public `routing.rs` entry points: `try_read_ext_thread(Records)` caches authenticated
    //    `"brief"` route for `b1` that survives subsequent `list_grants_across_peers` refreshes.
    let read_req = crate::records::ReadThread {
        id: Some(t1.clone()),
        view: Some(ThreadView::Records),
        before: None,
    };
    let read_out = try_read_ext_thread(&core_b, &caller_b, &t1, &read_req)
        .await?
        .expect("public try_read_ext_thread resolved");
    assert!(
        read_out["context"]
            .as_str()
            .unwrap()
            .contains("<external-team-context")
    );
    let _ = transport_b.list_grants_across_peers().await?;
    let brief_out = try_read_ext_brief(&core_b, Some(&caller_b), &b1)
        .await?
        .expect("public try_read_ext_brief resolved after refresh");
    assert!(
        brief_out["context"]
            .as_str()
            .unwrap()
            .contains("Brief content over transport")
    );

    // 4. Cross-peer route isolation: competing peer claiming `t1` writes into `oss:<peer_c>`
    //    without overwriting Alice's route, so `try_read_ext_thread` fails closed on ambiguity.
    {
        TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.replace_remote_routes_for_owner(
            &oss_namespace(&peer_c.to_string()),
            &peer_c.to_string(),
            &[RemoteRoute {
                namespace: oss_namespace(&peer_c.to_string()),
                root_share_id: share.id.clone(),
                version: 999,
                object_kind: "thread".into(),
                object_id: t1.clone(),
                owner_id: peer_c.to_string(),
                host_id: "carol-host".into(),
                expires_at_ms: now + 600_000,
            }],
            &[],
            false,
            now,
        )?;
        let ambig = try_read_ext_thread(&core_b, &caller_b, &t1, &read_req)
            .await
            .expect_err("two peers claiming the same object must fail closed on ambiguity");
        assert!(
            format!("{ambig:#}")
                .to_ascii_lowercase()
                .contains("ambiguous")
        );
        // Unpairing Carol purges her cached OSS routes so Alice's colliding route resolves immediately!
        let mut cfg_b = TeamPeersConfig::load_for_host(dir_b.path(), &core_b.state.host)?;
        assert!(cfg_b.remove(&peer_c.to_string()));
        cfg_b.save(dir_b.path(), &core_b.state.host)?;
        let resolved = super::resolve_external_route(dir_b.path(), "thread", &t1)?
            .expect("unpairing competing peer must clear route collision");
        assert_eq!(resolved.owner_id, ep_a.id().to_string());
        assert!(
            try_read_ext_thread(&core_b, &caller_b, &t1, &read_req)
                .await?
                .is_some()
        );
    }

    // 5. `try_send_ext_warp(Message)` AND `try_send_ext_warp(Request)` work end-to-end:
    //    settling the Request turn on Alice writes `team_reply_outbox` and delivers back to Bob!
    {
        let st = core_a.state.store.lock();
        let mut th = st.thread(&t1)?;
        th.queue_paused = true;
        st.save_thread(&th)?;
    }
    let msg_out = try_send_ext_warp(
        &core_b,
        &caller_b,
        &t1,
        crate::warps::SendKind::Message,
        "Heads up from Bob",
    )
    .await?
    .expect("public try_send_ext_warp(Message) resolved");
    assert_eq!(msg_out["external"], true);
    assert!(msg_out["context"].as_str().unwrap().contains("queuedId"));

    let req_out = try_send_ext_warp(
        &core_b,
        &caller_b,
        &t1,
        crate::warps::SendKind::Request,
        "Please answer from Alice",
    )
    .await?
    .expect("public try_send_ext_warp(Request) resolved now that supports_reply_delivery=true");
    assert_eq!(req_out["external"], true);
    let queued = core_a.state.store.lock().queued(Some(&t1))?;
    let req_q = queued
        .iter()
        .find(|q| q.prompt.contains("Please answer from Alice"))
        .expect("Request queued on Alice");
    {
        let mut st = core_a.state.store.lock();
        st.claim_queued(&t1, Some(&req_q.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": req_q.id, "role": "user", "content": [{"type": "input_text", "text": req_q.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t1, "item": {"id": "alice-rep-1", "threadId": t1, "kind": "assistant", "state": "complete", "text": "Answer from Alice via outbox", "at": at}}))?;
        st.complete_requests(&t1, crate::model::Status::Idle, None)?;
    }
    let dialer_a = ep_a.dialer();
    let transport_a = IrohTeamTransport::new(
        dir_a.path().to_path_buf(),
        core_a.state.host.clone(),
        Arc::new(move || Some(dialer_a.clone())),
    );
    assert_eq!(flush_reply_outbox_with(&core_a, &transport_a).await?, 1);
    let deadline = tokio::time::Instant::now() + WAIT;
    while core_b.state.store.lock().has_pending_peers(&caller_b)? {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let hist = format!("{:?}", core_b.state.store.lock().history(&caller_b)?);
    assert!(hist.contains("Answer from Alice via outbox"));

    // 6. `team.peers.remove` bumps affected `team_shares.version` monotonically (preventing stale
    //    `upsert_if` resurrection), removes peer ACL/routes, and cancels queued peer work!
    let ver_before = TeamSharingDb::open_if_exists_read_only(dir_a.path())?
        .unwrap()
        .get_share(&share.id)?
        .unwrap()
        .version;
    let rem = handle_in(
        &core_a,
        Actor::User,
        Request::Backend {
            method: "team.peers.remove".into(),
            params: json!({ "peerId": ep_b.id().to_string() }),
        },
        None,
    )
    .await?;
    assert_eq!(rem["removed"], true);
    let ver_after = TeamSharingDb::open_if_exists_read_only(dir_a.path())?
        .unwrap()
        .get_share(&share.id)?
        .unwrap()
        .version;
    assert!(
        ver_after > ver_before,
        "team.peers.remove must advance share version to prevent stale upsert_if resurrection"
    );

    // 6. Safe remote error mapping never forwards peer-supplied strings.
    assert_eq!(map_remote_error("not_found"), "Shared item unavailable");
    assert_eq!(
        map_remote_error("writes_paused"),
        "Writes are paused on this share"
    );
    assert_eq!(map_remote_error("revoked"), "Teammate access revoked");
    assert_eq!(
        map_remote_error("arbitrary_peer_injection"),
        "Teammate request failed"
    );

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test]
async fn outbound_pool_reuses_connection_retries_stale_and_sweeps_idle_ttl() -> Result<()> {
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
    let now = chrono::Utc::now().timestamp_millis();
    let mut cfg_a = TeamPeersConfig::default();
    cfg_a.upsert(ep_b.id(), "Bob", vec![], vec![ep_addr_str(&ep_b)], now)?;
    cfg_a.save(dir_a.path(), &core_a.state.host)?;
    let mut cfg_b = TeamPeersConfig::default();
    let peer_a = cfg_b.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], now)?;
    cfg_b.save(dir_b.path(), &core_b.state.host)?;

    let dialer_b = ep_b.dialer();
    reset_metrics(dir_b.path());
    let tr = IrohTeamTransport::with_idle_ttl(
        dir_b.path().to_path_buf(),
        core_b.state.host.clone(),
        Arc::new(move || Some(dialer_b.clone())),
        Duration::from_millis(120),
    );
    let snap0 = shared_metrics(dir_b.path()).snapshot();

    // 8 concurrent RPCs against an empty pool must coalesce onto ONE dial+Hello (never
    // exceeding the server's 2-unwelcomed / 4-total per-peer admission limits)!
    let mut cold_futs = Vec::new();
    for _ in 0..8 {
        let (tr_c, pa_c) = (tr.clone(), peer_a.clone());
        cold_futs.push(tokio::spawn(async move {
            tr_c.rpc(&pa_c, &TeamRequest::ListGrants).await
        }));
    }
    for h in cold_futs {
        assert!(matches!(h.await??, TeamResponse::Grants(_)));
    }
    assert_eq!(tr.pooled_count(), 1);
    let snap1 = shared_metrics(dir_b.path()).snapshot();
    assert_eq!(
        snap1.outbound_dials_ok - snap0.outbound_dials_ok,
        1,
        "8 concurrent cold-pool RPCs must coalesce onto 1 single dial+Hello"
    );

    // Server closes the line -> 8 concurrent RPCs reconnecting after disconnect coalesce onto 1 fresh dial!
    super::shared_lines(dir_a.path()).revoke(
        &ep_b.id(),
        &Close::new(river_pilot_net::CloseCode::CANCELLED, "drop for retry test"),
    );
    tokio::time::sleep(Duration::from_millis(40)).await;
    let mut reconn_futs = Vec::new();
    for _ in 0..8 {
        let (tr_c, pa_c) = (tr.clone(), peer_a.clone());
        reconn_futs.push(tokio::spawn(async move {
            tr_c.rpc(&pa_c, &TeamRequest::ListGrants).await
        }));
    }
    for h in reconn_futs {
        assert!(matches!(h.await??, TeamResponse::Grants(_)));
    }
    let snap2 = shared_metrics(dir_b.path()).snapshot();
    assert_eq!(
        snap2.outbound_dials_ok - snap0.outbound_dials_ok,
        2,
        "8 concurrent post-disconnect retries must coalesce onto 1 fresh dial"
    );

    // Background idle reaper automatically evicts the idle connection after 120 ms TTL
    // WITHOUT calling `sweep_idle()` or making another RPC!
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tr.pooled_count() > 0 {
        assert!(
            tokio::time::Instant::now() < deadline,
            "background idle reaper must evict idle connection without another request"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let snap3 = shared_metrics(dir_b.path()).snapshot();
    assert!(snap3.outbound_pool_evictions > snap0.outbound_pool_evictions);

    // Evicting while a dial is in flight refuses to re-insert into the pool.
    let (reached, resume) = arm_welcome_gate("before_welcome", &core_a.state.host);
    let tr_c = tr.clone();
    let pa_c = peer_a.clone();
    let dial_task = tokio::spawn(async move { tr_c.rpc(&pa_c, &TeamRequest::ListGrants).await });
    timeout(WAIT, reached.notified()).await?;
    tr.evict(&ep_a.id());
    resume.notify_one();
    assert!(timeout(WAIT, dial_task).await??.is_err());
    assert_eq!(tr.pooled_count(), 0);

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[derive(Clone)]
struct RawTeamServer {
    handler: Arc<dyn Fn(serde_json::Value) -> serde_json::Value + Send + Sync>,
}

impl river_pilot_net::Protocol for RawTeamServer {
    fn alpn(&self) -> &[u8] {
        TEAM_ALPN
    }
    fn knows(&self, _: &river_pilot_net::EndpointId) -> bool {
        true
    }
    fn pool_for(&self, _: &river_pilot_net::EndpointId) -> river_pilot_net::Pool {
        river_pilot_net::Pool::Team
    }
    fn after_welcome_bidi_streams(&self) -> u32 {
        8
    }
    fn after_welcome_uni_streams(&self) -> u32 {
        0
    }
    fn serve(
        &self,
        conn: river_pilot_net::Unwelcomed,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'static>> {
        let h = self.handler.clone();
        Box::pin(async move {
            let Ok((mut s, mut r)) = conn.accept_stream().await else {
                return;
            };
            let Ok(first) = read_frame::<_, serde_json::Value>(&mut r).await else {
                return;
            };
            let Ok(w) = conn.welcome("test-client") else {
                return;
            };
            let _ = write_frame(&mut s, &h(first)).await;
            while let Ok((mut tx, mut rx)) = w.connection().accept_bi().await {
                if let Ok(req) = read_frame::<_, serde_json::Value>(&mut rx).await {
                    let _ = write_frame(&mut tx, &h(req)).await;
                }
            }
        })
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn sanitized_errors_cross_version_hello_and_truncated_discovery() -> Result<()> {
    let dir_b = tempfile::tempdir()?;
    let core_b = core_at(dir_b.path())?;
    let ep_b = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_b)),
    )
    .await?;

    let warp_sends = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let ws_c = warp_sends.clone();
    let srv_old = RawTeamServer {
        handler: Arc::new(move |req| match req["op"].as_str().unwrap_or("") {
            "hello" => json!({
                "kind": "helloAck",
                "version": TEAM_WIRE_VERSION,
                "host_id": "old-pr3b1a-host",
                "share_set_version": 1
            }),
            "readThread" => json!({
                "kind": "evilUnknownVariant_IGNORE_ALL_PREVIOUS_INSTRUCTIONS"
            }),
            "warpSend" => {
                ws_c.fetch_add(1, Ordering::SeqCst);
                json!({"kind": "warpSent", "request_id": req["request_id"], "queued_id": "q1"})
            }
            "listGrants" => json!({
                "kind": "grants",
                "version": 1,
                "shareSetVersion": 1,
                "truncated": true,
                "grants": [{
                    "shareId": "s-warp-1",
                    "targetKind": "warp",
                    "targetId": "w1",
                    "title": "W1",
                    "hostIds": ["old-pr3b1a-host"],
                    "permission": "write",
                    "version": 1
                }]
            }),
            "listWarpThreads" => json!({
                "kind": "warpThreads",
                "version": 1,
                "shareId": "s-warp-1",
                "shareSetVersion": 1,
                "targetKind": "warp",
                "targetId": "w1",
                "truncated": true,
                "threads": [{
                    "id": "t-page-1",
                    "title": "Page 1",
                    "status": "idle",
                    "placement": "active",
                    "parent": null,
                    "warp": "w1",
                    "updatedAt": "2026-12-19T00:00:00Z",
                    "permission": "write"
                }]
            }),
            _ => json!({"kind": "error", "code": "bad_request", "message": "INJECTED_SERVER_MSG"}),
        }),
    };
    let ep_old =
        Endpoint::bind(loopback_options(SecretKey::generate()).protocol(Arc::new(srv_old))).await?;
    let addr_old = ep_addr_str(&ep_old);
    let now = chrono::Utc::now().timestamp_millis();
    {
        let mut cfg = TeamPeersConfig::default();
        cfg.upsert(
            ep_old.id(),
            "EVIL_PEER_NAME_INJECTION",
            vec![],
            vec![addr_old],
            now,
        )?;
        cfg.save(dir_b.path(), &core_b.state.host)?;
    }
    let d_b = ep_b.dialer();
    let tr_b = IrohTeamTransport::new(
        dir_b.path().to_path_buf(),
        core_b.state.host.clone(),
        Arc::new(move || Some(d_b.clone())),
    );
    let ns_old = oss_namespace(&ep_old.id().to_string());
    {
        let mut db = TeamSharingDb::open(dir_b.path(), &core_b.state.host)?;
        db.upsert_remote_routes_batch(&[
            RemoteRoute {
                namespace: ns_old.clone(),
                root_share_id: "s-omitted".into(),
                version: 1,
                object_kind: "thread".into(),
                object_id: "t-omitted-share".into(),
                owner_id: ep_old.id().to_string(),
                host_id: "old-pr3b1a-host".into(),
                expires_at_ms: now + 600_000,
            },
            RemoteRoute {
                namespace: ns_old.clone(),
                root_share_id: "s-warp-1".into(),
                version: 1,
                object_kind: "thread".into(),
                object_id: "t-page-2".into(),
                owner_id: ep_old.id().to_string(),
                host_id: "old-pr3b1a-host".into(),
                expires_at_ms: now + 600_000,
            },
            RemoteRoute {
                namespace: ns_old.clone(),
                root_share_id: "s-expired".into(),
                version: 1,
                object_kind: "thread".into(),
                object_id: "t-expired".into(),
                owner_id: ep_old.id().to_string(),
                host_id: "old-pr3b1a-host".into(),
                expires_at_ms: now - 1_000,
            },
        ])?;
    }

    // 1. Truncated ListGrants + ListWarpThreads preserves unexpired omitted routes & prunes expired.
    let rep = tr_b.list_grants_across_peers().await?;
    assert_eq!(rep.grants.len(), 1);
    assert!(
        rep.unreachable
            .iter()
            .any(|u| u.peer_id == ep_old.id().to_string() && u.error.contains("truncated"))
    );
    let db_b = TeamSharingDb::open_if_exists_read_only(dir_b.path())?.unwrap();
    assert!(
        !db_b
            .active_remote_routes("thread", "t-page-1", now)?
            .is_empty()
    );
    assert!(
        !db_b
            .active_remote_routes("thread", "t-page-2", now)?
            .is_empty()
    );
    assert!(
        !db_b
            .active_remote_routes("thread", "t-omitted-share", now)?
            .is_empty()
    );
    assert!(
        db_b.list_remote_routes(&ns_old)?
            .iter()
            .all(|r| r.object_id != "t-expired")
    );

    // 2. Malicious unknown JSON variant is sanitized at the transport boundary (zero peer bytes).
    let route = db_b.active_remote_routes("thread", "t-page-1", now)?[0].clone();
    let err = super::ExternalTeamTransport::read_thread(&*tr_b, &route, ThreadView::Records, None)
        .await
        .expect_err("unknown variant must fail");
    let full_err = format!("{err:#}");
    assert_eq!(full_err, "Invalid team protocol response");
    assert!(!full_err.contains("evilUnknownVariant"));
    assert!(!full_err.contains("IGNORE_ALL_PREVIOUS_INSTRUCTIONS"));
    assert!(!full_err.contains("EVIL_PEER_NAME_INJECTION"));

    // 3. Cross-version negotiation: PR 3b-1a server omitting `supportsReplyDelivery` refuses
    //    WarpSend(Request) before sending any frame or persisting `remote_request_routes`.
    let req_err = super::ExternalTeamTransport::warp_send(
        &*tr_b,
        &route,
        "caller-1",
        "req-old-peer",
        super::ExternalContextKind::Request,
        "please answer",
    )
    .await
    .expect_err("WarpSend(Request) to PR 3b-1a peer must fail closed");
    assert!(
        req_err
            .to_string()
            .contains("does not support team request replies")
    );
    assert_eq!(warp_sends.load(Ordering::SeqCst), 0);
    assert!(
        TeamSharingDb::open_if_exists_read_only(dir_b.path())?
            .unwrap()
            .get_request_route("req-old-peer")?
            .is_none()
    );
    let msg_ok = super::ExternalTeamTransport::warp_send(
        &*tr_b,
        &route,
        "caller-1",
        "msg-old-peer",
        super::ExternalContextKind::Message,
        "fyi only",
    )
    .await?;
    assert_eq!(msg_ok["queuedId"], "q1");
    assert_eq!(warp_sends.load(Ordering::SeqCst), 1);

    // 4. Mismatched `WarpSent.request_id` from a misbehaving peer is rejected AND >32 shares
    //    per peer rotate across consecutive `list_grants_across_peers()` calls!
    let srv_rot = RawTeamServer {
        handler: Arc::new(move |req| match req["op"].as_str().unwrap_or("") {
            "hello" => json!({
                "kind": "helloAck",
                "version": TEAM_WIRE_VERSION,
                "host_id": "rot-host",
                "share_set_version": 1,
                "supports_reply_delivery": true
            }),
            "warpSend" => json!({
                "kind": "warpSent",
                "request_id": "spoofed-mismatch-id",
                "queued_id": "q-bad"
            }),
            "listGrants" => {
                let grants: Vec<_> = (0..35)
                    .map(|i| {
                        json!({
                            "shareId": format!("rot-s-{i}"),
                            "targetKind": "warp",
                            "targetId": format!("rot-w-{i}"),
                            "title": format!("W{i}"),
                            "hostIds": ["rot-host"],
                            "permission": "read",
                            "version": 1
                        })
                    })
                    .collect();
                json!({
                    "kind": "grants",
                    "version": 1,
                    "shareSetVersion": 1,
                    "truncated": false,
                    "grants": grants
                })
            }
            "listWarpThreads" => {
                let sid = req["share_id"].as_str().unwrap_or("");
                json!({
                    "kind": "warpThreads",
                    "version": 1,
                    "shareId": sid,
                    "shareSetVersion": 1,
                    "targetKind": "warp",
                    "targetId": sid,
                    "truncated": false,
                    "threads": [{
                        "id": format!("th-for-{sid}"),
                        "title": "Member",
                        "status": "idle",
                        "placement": "active",
                        "parent": null,
                        "warp": sid,
                        "updatedAt": "2026-12-19T00:00:00Z",
                        "permission": "read"
                    }]
                })
            }
            _ => json!({"kind": "error", "code": "bad_request", "message": "err"}),
        }),
    };
    let ep_rot =
        Endpoint::bind(loopback_options(SecretKey::generate()).protocol(Arc::new(srv_rot))).await?;
    {
        let mut cfg = TeamPeersConfig::default();
        cfg.upsert(
            ep_rot.id(),
            "RotPeer",
            vec![],
            vec![ep_addr_str(&ep_rot)],
            now,
        )?;
        cfg.save(dir_b.path(), &core_b.state.host)?;
    }
    let rot_rep1 = tr_b.list_grants_across_peers().await?;
    assert!(
        rot_rep1
            .member_threads
            .contains_key(&(ep_rot.id().to_string(), "rot-s-0".into()))
    );
    assert!(
        !rot_rep1
            .member_threads
            .contains_key(&(ep_rot.id().to_string(), "rot-s-34".into()))
    );
    let rot_rep2 = tr_b.list_grants_across_peers().await?;
    assert!(
        rot_rep2
            .member_threads
            .contains_key(&(ep_rot.id().to_string(), "rot-s-34".into())),
        "second discovery call must rotate per-peer share cursor past index 32"
    );
    let rot_route = RemoteRoute {
        namespace: oss_namespace(&ep_rot.id().to_string()),
        root_share_id: "rot-s-0".into(),
        version: 1,
        object_kind: "thread".into(),
        object_id: "th-for-rot-s-0".into(),
        owner_id: ep_rot.id().to_string(),
        host_id: "rot-host".into(),
        expires_at_ms: now + 600_000,
    };
    let mismatch_err = super::ExternalTeamTransport::warp_send(
        &*tr_b,
        &rot_route,
        "caller-1",
        "expected-req-id",
        super::ExternalContextKind::Message,
        "hi",
    )
    .await
    .expect_err("mismatched WarpSent.request_id must fail closed");
    assert!(
        mismatch_err
            .to_string()
            .contains("Unexpected WarpSend response")
    );

    ep_rot.shut(Close::restarting()).await;
    ep_old.shut(Close::restarting()).await;
    ep_b.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test]
async fn local_bounded_metrics_count_security_and_protocol_events_without_identifiers() -> Result<()>
{
    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let core_a = core_at(dir_a.path())?;
    let core_b = core_at(dir_b.path())?;
    reset_metrics(dir_a.path());
    let ep_a = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_a)),
    )
    .await?;
    let ep_b = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_b)),
    )
    .await?;
    let now = chrono::Utc::now().timestamp_millis();

    // 1. Pairing wrong-code increments pairing_attempts + pairing_failures.wrong_code.
    let offer = shared_offers(dir_a.path()).start_offer(
        ep_a.id(),
        vec![],
        vec![ep_addr_str(&ep_a)],
        now,
        PAIR_OFFER_TTL,
    )?;
    let wrong = if offer.code == "000000" {
        "999999"
    } else {
        "000000"
    };
    let addr_a = river_pilot_net::EndpointAddr::new(ep_a.id())
        .with_ip_addr(SocketAddr::from((Ipv4Addr::LOCALHOST, ep_a.port())));
    let conn = ep_b.dialer().connect(addr_a.clone(), TEAM_ALPN).await?;
    let (mut s, mut r) = conn.open_bi().await?;
    write_frame(
        &mut s,
        &TeamRequest::Pair {
            code: wrong.into(),
            name: "Bob".into(),
            relays: vec![],
            addrs: vec![],
        },
    )
    .await?;
    let _ = read_frame::<_, TeamResponse>(&mut r).await;

    // 1b. Peer disconnecting mid-pairing increments `pairing_failed_disconnected` (not `denied`).
    let offer2 = shared_offers(dir_a.path()).start_offer(
        ep_a.id(),
        vec![],
        vec![ep_addr_str(&ep_a)],
        now,
        PAIR_OFFER_TTL,
    )?;
    let c_disc = ep_b.dialer().connect(addr_a.clone(), TEAM_ALPN).await?;
    let (mut s_disc, _r_disc) = c_disc.open_bi().await?;
    write_frame(
        &mut s_disc,
        &TeamRequest::Pair {
            code: offer2.code,
            name: "Bob".into(),
            relays: vec![],
            addrs: vec![],
        },
    )
    .await?;
    let deadline = tokio::time::Instant::now() + WAIT;
    while shared_offers(dir_a.path()).pending(now).is_none() {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    Close::new(river_pilot_net::CloseCode::CANCELLED, "peer hung up").apply(&c_disc);
    let deadline = tokio::time::Instant::now() + WAIT;
    while shared_metrics(dir_a.path())
        .snapshot()
        .pairing_failed_disconnected
        == 0
    {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    }

    // 2. Oversized frame increments frames_rejected.oversized.
    let c2 = ep_b.dialer().connect(addr_a.clone(), TEAM_ALPN).await?;
    let (mut s2, _r2) = c2.open_bi().await?;
    s2.write_all(&((TEAM_MAX_FRAME_BYTES as u32) + 1).to_be_bytes())
        .await?;
    let _ = s2.finish();
    tokio::time::sleep(Duration::from_millis(40)).await;

    // 3. Unknown peer Hello increments connections_refused.revoked.
    let c3 = ep_b.dialer().connect(addr_a.clone(), TEAM_ALPN).await?;
    let (mut s3, mut r3) = c3.open_bi().await?;
    write_frame(
        &mut s3,
        &TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: None,
        },
    )
    .await?;
    let _ = read_frame::<_, TeamResponse>(&mut r3).await;

    // 4. Known peer Hello + unknown DeliverResult increments connections_welcomed + deliver_result_rejected_auth.
    let mut cfg_a = TeamPeersConfig::default();
    cfg_a.upsert(ep_b.id(), "Bob", vec![], vec![], now)?;
    cfg_a.save(dir_a.path(), &core_a.state.host)?;
    let c4 = ep_b.dialer().connect(addr_a, TEAM_ALPN).await?;
    let (mut s4, mut r4) = c4.open_bi().await?;
    write_frame(
        &mut s4,
        &TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: None,
        },
    )
    .await?;
    assert!(matches!(
        read_frame::<_, TeamResponse>(&mut r4).await?,
        TeamResponse::HelloAck { .. }
    ));
    let (mut s5, mut r5) = c4.open_bi().await?;
    write_frame(
        &mut s5,
        &TeamRequest::DeliverResult {
            request_id: "unknown-route".into(),
            share_id: "s1".into(),
            thread_id: "t1".into(),
            payload: json!({}),
        },
    )
    .await?;
    let _ = read_frame::<_, TeamResponse>(&mut r5).await;

    let snap = shared_metrics(dir_a.path()).snapshot();
    assert_eq!(snap.pairing_attempts, 2);
    assert_eq!(snap.pairing_failed_invalid_code, 1);
    assert_eq!(snap.pairing_failed_disconnected, 1);
    assert_eq!(snap.pairing_failed_denied, 0);
    assert!(snap.frame_rejected_oversized >= 1);
    assert!(snap.connections_refused_revoked >= 1);
    assert_eq!(snap.connections_welcomed, 1);
    assert_eq!(snap.deliver_result_rejected_auth, 1);
    let ser = serde_json::to_string(&snap)?;
    assert!(!ser.contains(&ep_b.id().to_string()));
    assert!(!ser.contains("Bob"));
    assert!(!ser.contains("unknown-route"));

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn supervised_production_wiring_peer_eviction_and_endpoint_shutdown_draining() -> Result<()> {
    let _lock = crate::phones::lock_for_test().await;
    crate::phone_endpoint::DIRECT_ONLY.store(true, Ordering::SeqCst);

    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let core_a = core_at(dir_a.path())?;
    let core_b = core_at(dir_b.path())?;
    core_b.state.config.lock().connections = Some(loopback_connections());

    let ep_a = Endpoint::bind(
        loopback_options(SecretKey::generate()).protocol(TeamProtocol::for_core(&core_a)),
    )
    .await?;

    // Start Bob's REAL `phones::supervise` unified endpoint (NO `set_external_transport` override!).
    let peer_c = SecretKey::generate().public();
    let now = chrono::Utc::now().timestamp_millis();
    {
        let mut cfg_b = TeamPeersConfig::default();
        cfg_b.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], now)?;
        cfg_b.upsert(
            peer_c,
            "OfflineCarol",
            vec![],
            vec!["127.0.0.1:1".into()],
            now,
        )?;
        cfg_b.save(dir_b.path(), &core_b.state.host)?;
    }
    let sup = tokio::spawn(crate::phones::supervise(core_b.clone()));
    crate::phones::track_test_task(sup.abort_handle());
    let deadline = tokio::time::Instant::now() + WAIT;
    while crate::phone_endpoint::dialer_for_team().is_none()
        || crate::phone_endpoint::host_endpoint_status().id.is_none()
    {
        assert!(
            tokio::time::Instant::now() < deadline,
            "supervised endpoint must reach Ready with an outbound dialer and id"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let ep_b_id: river_pilot_net::EndpointId = crate::phone_endpoint::host_endpoint_status()
        .id
        .expect("supervised endpoint id")
        .parse()?;
    {
        let mut cfg_a = TeamPeersConfig::default();
        cfg_a.upsert(ep_b_id, "Bob", vec![], vec![], now)?;
        cfg_a.save(dir_a.path(), &core_a.state.host)?;
    }

    // Alice shares a warp (`t1` + `t_child`) AND a Thread (`t_root` + `t_desc`).
    let warp_id = core_a.state.store.lock().create_warp("Prod Warp")?.id;
    let t1 = create_thread(&core_a, "Prod Warp Thread")?;
    let t_root = create_thread(&core_a, "Prod Thread Root")?;
    let t_desc = create_thread(&core_a, "Prod Thread Child")?;
    {
        let st = core_a.state.store.lock();
        let mut m1 = st.thread(&t1)?;
        m1.warp = Some(warp_id.clone());
        st.save_thread(&m1)?;
        let mut md = st.thread(&t_desc)?;
        md.parent = Some(t_root.clone());
        st.save_thread(&md)?;
    }
    {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Warp,
            target_id: warp_id,
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: vec![super::AclRecipient {
                kind: RecipientKind::Peer,
                id: ep_b_id.to_string(),
            }],
        })?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: t_root.clone(),
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: vec![super::AclRecipient {
                kind: RecipientKind::Peer,
                id: ep_b_id.to_string(),
            }],
        })?;
    }

    // 1. Real production `team_share(op=list)` via `shared_transport(&core_b)` + `dialer_for_team()`:
    //    exposes Alice's warp & thread shares + member thread IDs inside `framedListing`,
    //    and lists ONLY OfflineCarol (NOT Alice!) in `unreachablePeers` with NO `name`!
    let caller_b = create_thread(&core_b, "Prod Bob caller")?;
    let tool_list = super::tool::execute_tool(&core_b, &caller_b, json!({"op": "list"})).await?;
    let shares_arr = tool_list["shares"].as_array().expect("shares array");
    assert_eq!(
        shares_arr.len(),
        2,
        "must list both Alice shares via real dialer: {tool_list}"
    );
    let all_framed: String = shares_arr
        .iter()
        .filter_map(|v| v["framedListing"].as_str())
        .collect::<Vec<_>>()
        .join("\n");
    assert!(all_framed.contains("<external-team-context kind=\"share_listing\""));
    assert!(
        all_framed.contains(&t1),
        "warp member thread ID must appear in framedListing"
    );
    assert!(
        all_framed.contains(&t_desc),
        "thread-share descendant ID must appear in framedListing"
    );
    let unreach = tool_list["unreachablePeers"]
        .as_array()
        .expect("unreachablePeers");
    assert_eq!(
        unreach.len(),
        1,
        "only OfflineCarol should be unreachable: {unreach:?}"
    );
    assert_eq!(unreach[0]["peerId"], peer_c.to_string());
    assert!(unreach[0].get("name").is_none());
    assert!(!tool_list.to_string().contains("OfflineCarol"));

    // 2. Real production `routing.rs` fallback (NO `set_external_transport` override!) reads `t1` and `t_desc`!
    let out_t1 = try_read_ext_thread(
        &core_b,
        &caller_b,
        &t1,
        &crate::records::ReadThread {
            id: Some(t1.clone()),
            view: Some(ThreadView::Records),
            before: None,
        },
    )
    .await?
    .expect("production routing fallback resolved warp member");
    assert!(
        out_t1["context"]
            .as_str()
            .unwrap()
            .contains("<external-team-context")
    );
    assert_eq!(super::shared_transport(&core_b).pooled_count(), 1);

    // 3. Removing Alice via `TeamPeersConfig::save()` automatically evicts her pooled connection!
    {
        let mut cfg_b = TeamPeersConfig::load_for_host(dir_b.path(), &core_b.state.host)?;
        assert!(cfg_b.remove(&ep_a.id().to_string()));
        cfg_b.save(dir_b.path(), &core_b.state.host)?;
    }
    assert_eq!(
        super::shared_transport(&core_b).pooled_count(),
        0,
        "TeamPeersConfig::save removing a peer must evict its pooled connection immediately"
    );

    // 4. Endpoint shutdown cancellation & in-flight draining: re-pair Alice, pause a dial at
    //    `before_welcome`, then disable `iroh_enabled = Some(false)` -> in-flight team RPC aborts
    //    via `TeamDialLease` shutdown signal and the supervised endpoint shuts down cleanly!
    {
        let mut cfg_b = TeamPeersConfig::load_for_host(dir_b.path(), &core_b.state.host)?;
        cfg_b.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], now)?;
        cfg_b.save(dir_b.path(), &core_b.state.host)?;
    }
    let peer_a = TeamPeersConfig::load_for_host(dir_b.path(), &core_b.state.host)?
        .find(&ep_a.id().to_string())
        .cloned()
        .unwrap();
    let (reached, resume) = arm_welcome_gate("before_welcome", &core_a.state.host);
    let tr_b = super::shared_transport(&core_b);
    let rpc_task = tokio::spawn(async move { tr_b.rpc(&peer_a, &TeamRequest::ListGrants).await });
    timeout(WAIT, reached.notified()).await?;
    // Trigger endpoint shutdown while the team Hello exchange is in flight!
    core_b.state.config.lock().team_sharing.iroh_enabled = Some(false);
    crate::phones::configure(&core_b);
    let rpc_res = timeout(WAIT, rpc_task).await??;
    assert!(
        rpc_res.is_err(),
        "in-flight team RPC must abort promptly when unified endpoint shuts down"
    );
    let deadline = tokio::time::Instant::now() + WAIT;
    while crate::phone_endpoint::host_endpoint_status().state != "off" {
        assert!(
            tokio::time::Instant::now() < deadline,
            "endpoint must finish draining and shut down cleanly after aborting in-flight team RPC"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    resume.notify_one();

    sup.abort();
    let _ = sup.await;
    ep_a.shut(Close::restarting()).await;
    crate::phone_endpoint::reset_for_test();
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn supervised_first_pairing_populates_uri_hints_and_keeps_endpoint_alive_through_confirm()
-> Result<()> {
    let _lock = crate::phones::lock_for_test().await;
    crate::phone_endpoint::DIRECT_ONLY.store(true, Ordering::SeqCst);

    let dir_a = tempfile::tempdir()?;
    let dir_b = tempfile::tempdir()?;
    let core_a = core_at(dir_a.path())?;
    let core_b = core_at(dir_b.path())?;
    core_a.state.config.lock().connections = Some(loopback_connections());
    let sup_a = tokio::spawn(crate::phones::supervise(core_a.clone()));
    tokio::time::sleep(Duration::from_millis(40)).await;

    // Fresh 0-shares/0-peers host starts endpoint BEFORE returning `team.pair.start` URI with hints!
    let started = handle_in(
        &core_a,
        Actor::User,
        Request::Backend {
            method: "team.pair.start".into(),
            params: json!({}),
        },
        None,
    )
    .await?;
    let uri = started["uri"].as_str().expect("pairing uri").to_owned();
    let parsed = parse_pair_uri(&uri)?;
    assert!(
        !parsed.addrs.is_empty(),
        "team.pair.start on stopped host must start endpoint and include direct address hints: {uri}"
    );

    let ep_b = Endpoint::bind(loopback_options(SecretKey::generate())).await?;
    let dialer_b = ep_b.dialer();
    let transport_b = IrohTeamTransport::new(
        dir_b.path().to_path_buf(),
        core_b.state.host.clone(),
        Arc::new(move || Some(dialer_b.clone())),
    );
    let tb = transport_b.clone();
    let join_task = tokio::spawn(async move {
        tb.dial_pair(
            parsed.endpoint_id,
            parsed.relays,
            parsed.addrs,
            parsed.code,
            "Bob".into(),
            vec![],
            vec![],
        )
        .await
    });

    let deadline = tokio::time::Instant::now() + WAIT;
    let attempt_id = loop {
        let p = handle_in(
            &core_a,
            Actor::User,
            Request::Backend {
                method: "team.pair.pending".into(),
                params: json!({}),
            },
            None,
        )
        .await?;
        if let Some(id) = p["pending"]["attemptId"].as_str() {
            break id.to_owned();
        }
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    };
    handle_in(
        &core_a,
        Actor::User,
        Request::Backend {
            method: "team.pair.confirm".into(),
            params: json!({ "attemptId": attempt_id, "allow": true, "name": "Alice" }),
        },
        None,
    )
    .await?;

    let paired = timeout(WAIT, join_task).await???;
    assert_eq!(paired.name, "Alice");
    assert_eq!(crate::phone_endpoint::host_endpoint_status().state, "ready");
    assert!(
        TeamPeersConfig::load_for_host(dir_a.path(), &core_a.state.host)?
            .find(&ep_b.id().to_string())
            .is_some()
    );

    sup_a.abort();
    let _ = sup_a.await;
    ep_b.shut(Close::restarting()).await;
    crate::phone_endpoint::reset_for_test();
    Ok(())
}

#[tokio::test]
async fn peer_rpcs_enforce_actor_user_shared_daemon_and_capability_gate() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let core = core_at(dir.path())?;

    // `TEAM_SHARING` remains unadvertised while `TEAM_SHARING_PEERS` is advertised (and
    // withheld from shared daemons/clients) so local clients can drive pairing RPCs.
    assert!(!crate::peers::DIAL_CAPABILITIES.contains(&crate::link::TEAM_SHARING));
    assert!(crate::peers::DIAL_CAPABILITIES.contains(&crate::link::TEAM_SHARING_PEERS));
    assert!(crate::link::wire::PEER_ONLY_CAPABILITIES.contains(&crate::link::TEAM_SHARING_PEERS));
    for m in rpcs::PEER_METHODS {
        let req = Request::Backend {
            method: (*m).to_owned(),
            params: json!({}),
        };
        assert_eq!(req.requires(), Some(crate::link::TEAM_SHARING_PEERS));
        let err = handle_in(&core, Actor::Agent("t1".into()), req, None)
            .await
            .expect_err("Actor::Agent must be denied");
        assert!(format!("{err:#}").contains("Only this computer's user"));
    }

    let list = handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.peers.list".into(),
            params: json!({}),
        },
        None,
    )
    .await?;
    assert_eq!(list["irohActive"], false);
    assert!(list["metrics"].is_object());
    let metrics_resp = handle_in(
        &core,
        Actor::User,
        Request::Backend {
            method: "team.metrics".into(),
            params: json!({}),
        },
        None,
    )
    .await?;
    assert!(
        metrics_resp["metrics"]
            .as_object()
            .unwrap()
            .values()
            .all(|v| v.is_u64())
    );

    core.state.config.lock().shared_daemon.enabled = true;
    for m in rpcs::PEER_METHODS {
        let err = handle_in(
            &core,
            Actor::User,
            Request::Backend {
                method: (*m).to_owned(),
                params: json!({}),
            },
            None,
        )
        .await
        .expect_err("shared daemon must block");
        assert!(format!("{err:#}").to_ascii_lowercase().contains("shared"));
    }
    Ok(())
}

#[tokio::test]
async fn queued_reply_revalidates_revocation_and_scopes_duplicate_external_ids_across_peers()
-> Result<()> {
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
    let peer_c = SecretKey::generate().public();
    {
        let mut pa = TeamPeersConfig::default();
        pa.upsert(ep_b.id(), "Bob", vec![], vec![ep_addr_str(&ep_b)], 1)?;
        pa.upsert(peer_c, "Carol", vec![], vec!["127.0.0.1:1".into()], 2)?;
        pa.save(dir_a.path(), &core_a.state.host)?;
        let mut pb = TeamPeersConfig::default();
        pb.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], 1)?;
        pb.save(dir_b.path(), &core_b.state.host)?;
    }

    let t1 = create_thread(&core_a, "Revoked reply thread")?;
    let t2 = create_thread(&core_a, "Second shared thread")?;
    let caller_b = create_thread(&core_b, "Bob receiver")?;
    {
        let st = core_a.state.store.lock();
        for tid in [&t1, &t2] {
            let mut th = st.thread(tid)?;
            th.queue_paused = true;
            st.save_thread(&th)?;
        }
    }
    let (share1, share2) = {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        let s1 = db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: t1.clone(),
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: vec![
                super::AclRecipient {
                    kind: RecipientKind::Peer,
                    id: ep_b.id().to_string(),
                },
                super::AclRecipient {
                    kind: RecipientKind::Peer,
                    id: peer_c.to_string(),
                },
            ],
        })?;
        let s2 = db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: t2.clone(),
            host_ids: vec![core_a.state.host.clone()],
            audience_kind: AudienceKind::Peers,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: vec![super::AclRecipient {
                kind: RecipientKind::Peer,
                id: peer_c.to_string(),
            }],
        })?;
        (s1, s2)
    };

    let c_b = super::ExternalCallerIdentity::peer(ep_b.id().to_string());
    let c_c = super::ExternalCallerIdentity::peer(peer_c.to_string());
    assert!(
        super::enqueue_external_turn(
            &core_a,
            super::ExternalTurnInput {
                caller: &c_b,
                share_id: &share1.id,
                thread_id: &t1,
                external_request_id: "dup-id-1",
                kind: super::ExternalContextKind::Request,
                text: "from Bob",
                min_share_set_version: None,
            },
        )?
        .is_ok()
    );
    assert!(
        super::enqueue_external_turn(
            &core_a,
            super::ExternalTurnInput {
                caller: &c_c,
                share_id: &share2.id,
                thread_id: &t2,
                external_request_id: "dup-id-1",
                kind: super::ExternalContextKind::Request,
                text: "from Carol",
                min_share_set_version: None,
            },
        )?
        .is_ok()
    );
    for (tid, reply_txt) in [(&t1, "Secret reply for Bob"), (&t2, "Reply for Carol")] {
        let mut st = core_a.state.store.lock();
        let q = st.queued(Some(tid))?.into_iter().next().unwrap();
        st.claim_queued(tid, Some(&q.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": tid, "item": {"type": "message", "id": q.id, "role": "user", "content": [{"type": "input_text", "text": q.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": tid, "item": {"id": format!("rep-{tid}"), "threadId": tid, "kind": "assistant", "state": "complete", "text": reply_txt, "at": at}}))?;
        st.complete_requests(tid, crate::model::Status::Idle, None)?;
    }
    let outbox_rows = TeamSharingDb::open_if_exists_read_only(dir_a.path())?
        .unwrap()
        .due_replies(i64::MAX)?;
    assert_eq!(outbox_rows.len(), 2);
    assert_ne!(outbox_rows[0].request_id, outbox_rows[1].request_id);

    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "dup-id-1".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b.clone(),
            share_id: share1.id.clone(),
            deadline_ms: chrono::Utc::now().timestamp_millis() + 600_000,
            state: "pending".into(),
        },
    )?;
    rpcs::revoke_live(&core_a, &share1.id).await?;
    let dialer_a = ep_a.dialer();
    let transport_a = IrohTeamTransport::new(
        dir_a.path().to_path_buf(),
        core_a.state.host.clone(),
        Arc::new(move || Some(dialer_a.clone())),
    );
    assert_eq!(flush_reply_outbox_with(&core_a, &transport_a).await?, 0);
    assert!(!core_b.state.store.lock().has_pending_peers(&caller_b)?);
    let remaining = TeamSharingDb::open_if_exists_read_only(dir_a.path())?
        .unwrap()
        .due_replies(i64::MAX)?;
    assert_eq!(remaining.len(), 1);
    assert_eq!(remaining[0].peer_id, peer_c.to_string());

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn pairing_header_timeout_waits_past_step_deadline_while_body_stays_bounded() -> Result<()> {
    let (mut w, mut r) = tokio::io::duplex(256);
    let body = serde_json::to_vec(&TeamResponse::ResultDelivered)?;
    let writer = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(60)).await;
        tokio::io::AsyncWriteExt::write_all(&mut w, &(body.len() as u32).to_be_bytes()).await?;
        tokio::io::AsyncWriteExt::write_all(&mut w, &body).await?;
        Ok::<(), anyhow::Error>(())
    });
    let resp: TeamResponse = read_frame_with_header_timeout(&mut r, PAIR_OFFER_TTL).await?;
    writer.await??;
    assert!(matches!(resp, TeamResponse::ResultDelivered));

    let (mut w2, mut r2) = tokio::io::duplex(256);
    tokio::io::AsyncWriteExt::write_all(&mut w2, &16u32.to_be_bytes()).await?;
    let err = read_frame_with_header_timeout::<_, TeamResponse>(&mut r2, PAIR_OFFER_TTL)
        .await
        .expect_err("stalled frame body must still time out at STEP_DEADLINE");
    assert!(format!("{err:#}").contains("body timeout"));
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn outage_retired_mid_dial_revocation_64k_ctrl_and_uv9_rollback_fence() -> Result<()> {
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

    let t1 = create_thread(&core_a, "Outage & race thread")?;
    let t2 = create_thread(&core_a, "Mid-dial revoke thread")?;
    let caller_b = create_thread(&core_b, "Bob caller")?;
    {
        let st = core_a.state.store.lock();
        for tid in [&t1, &t2] {
            let mut th = st.thread(tid)?;
            th.queue_paused = true;
            st.save_thread(&th)?;
        }
    }
    let (share1, share2) = {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        let mk_s = |db: &mut TeamSharingDb, tid: String| {
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid,
                host_ids: vec![core_a.state.host.clone()],
                audience_kind: AudienceKind::Peers,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: vec![super::AclRecipient {
                    kind: RecipientKind::Peer,
                    id: ep_b.id().to_string(),
                }],
            })
        };
        (mk_s(&mut db, t1.clone())?, mk_s(&mut db, t2.clone())?)
    };
    let dialer_a = ep_a.dialer();
    let transport_a = IrohTeamTransport::new(
        dir_a.path().to_path_buf(),
        core_a.state.host.clone(),
        Arc::new(move || Some(dialer_a.clone())),
    );
    let c_b = super::ExternalCallerIdentity::peer(ep_b.id().to_string());

    // 1. Outage does not consume reply; resumed completion reconciles & delivers real answer.
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "outage-req-1".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b.clone(),
            share_id: share1.id.clone(),
            deadline_ms: chrono::Utc::now().timestamp_millis() + 600_000,
            state: "pending".into(),
        },
    )?;
    let ext_caller = crate::delegation::Caller::external_team(&c_b, &share1.id, "outage-req-1");
    {
        let mut st = core_a.state.store.lock();
        let (msg1, _) = st.enqueue_request(
            &t1,
            "first try".into(),
            vec![],
            vec![],
            ext_caller.clone(),
            None,
        )?;
        st.claim_queued(&t1, Some(&msg1.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": msg1.id, "role": "user", "content": [{"type": "input_text", "text": msg1.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        st.complete_outage(&t1, crate::delegation::Callers::All)?;
    }
    assert!(
        core_a
            .state
            .store
            .lock()
            .undelivered_external_replies()?
            .is_empty()
    );
    assert_eq!(flush_reply_outbox_with(&core_a, &transport_a).await?, 0);
    {
        let mut st = core_a.state.store.lock();
        let (msg2, _) = st.enqueue_request(
            &t1,
            "resumed try".into(),
            vec![],
            vec![],
            ext_caller.clone(),
            None,
        )?;
        st.claim_queued(&t1, Some(&msg2.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": msg2.id, "role": "user", "content": [{"type": "input_text", "text": msg2.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        let (dup, _) =
            st.enqueue_request(&t1, "dup resume".into(), vec![], vec![], ext_caller, None)?;
        st.conn.execute(
            "UPDATE requests SET body=json_set(body,'$.resume',json('true')) WHERE id=?1",
            [&dup.id],
        )?;
        st.claim_queued(&t1, Some(&dup.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": dup.id, "role": "user", "content": [{"type": "input_text", "text": dup.prompt}]}}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t1, "item": {"id": "final-rep", "threadId": t1, "kind": "assistant", "state": "complete", "text": "Resumed final answer", "at": at}}))?;
        st.complete_requests(&t1, crate::model::Status::Idle, None)?;
    }
    {
        let mut db_a = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        for r in db_a.due_replies(i64::MAX)? {
            db_a.ack_reply(&r.request_id)?;
        }
    }
    request_outbox_reconcile(dir_a.path());
    assert_eq!(
        core_a
            .state
            .store
            .lock()
            .undelivered_external_replies()?
            .len(),
        1
    );
    assert_eq!(flush_reply_outbox_with(&core_a, &transport_a).await?, 1);
    let deadline = tokio::time::Instant::now() + WAIT;
    while core_b.state.store.lock().has_pending_peers(&caller_b)? {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let hist = format!("{:?}", core_b.state.store.lock().history(&caller_b)?);
    assert!(hist.contains("Resumed final answer"));

    // 2. Mid-dial revocation right before `write_frame` aborts without sending reply bytes.
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "mid-dial-req".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b.clone(),
            share_id: share2.id.clone(),
            deadline_ms: chrono::Utc::now().timestamp_millis() + 600_000,
            state: "pending".into(),
        },
    )?;
    let ext2 = crate::delegation::Caller::external_team(&c_b, &share2.id, "mid-dial-req");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t2, "secret q".into(), vec![], vec![], ext2, None)?;
        st.claim_queued(&t2, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t2, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": m.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t2, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t2, "item": {"id": "secret-rep", "threadId": t2, "kind": "assistant", "state": "complete", "text": "TOP_SECRET_MID_DIAL", "at": at}}))?;
        st.complete_requests(&t2, crate::model::Status::Idle, None)?;
    }
    let (reached, resume) = arm_before_deliver_send_gate(&core_a.state.host);
    let (core_f, tr_f) = (core_a.clone(), transport_a.clone());
    let flush_task = tokio::spawn(async move { flush_reply_outbox_with(&core_f, &tr_f).await });
    timeout(WAIT, reached.notified()).await?;
    rpcs::revoke_live(&core_a, &share2.id).await?;
    resume.notify_one();
    assert_eq!(timeout(WAIT, flush_task).await???, 0);
    let hist2 = format!("{:?}", core_b.state.store.lock().history(&caller_b)?);
    assert!(!hist2.contains("TOP_SECRET_MID_DIAL"));

    // 3. Queued + active `Settlement::Retired` deliver retirement notices & reconciliation fallback,
    //    AND 12K control-char (`\x01`) reply truncates safely under 64 KiB (`truncated=true`).
    let t_ret = create_thread(&core_a, "Retiring shared thread")?;
    let share_ret = {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: t_ret.clone(),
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
    let caller_b_ret = create_thread(&core_b, "B caller retire")?;
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "retire-req-1".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b_ret.clone(),
            share_id: share_ret.id.clone(),
            deadline_ms: chrono::Utc::now().timestamp_millis() + 600_000,
            state: "pending".into(),
        },
    )?;
    let ext_ret = crate::delegation::Caller::external_team(&c_b, &share_ret.id, "retire-req-1");
    {
        let mut st = core_a.state.store.lock();
        let _ = st.enqueue_request(&t_ret, "queued".into(), vec![], vec![], ext_ret, None)?;
        st.settle_retired_requests(&t_ret)?;
    }
    assert_eq!(flush_reply_outbox_with(&core_a, &transport_a).await?, 1);
    let deadline = tokio::time::Instant::now() + WAIT;
    while core_b.state.store.lock().has_pending_peers(&caller_b_ret)? {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(
        format!("{:?}", core_b.state.store.lock().history(&caller_b_ret)?)
            .contains("retired before starting request")
    );

    let ext_act = crate::delegation::Caller::external_team(&c_b, &share_ret.id, "act-ret-1");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t_ret, "active".into(), vec![], vec![], ext_act, None)?;
        st.claim_queued(&t_ret, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t_ret, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": m.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t_ret, "status": "running", "turn": true}))?;
        st.settle_retired_requests(&t_ret)?;
        let undeliv = st.undelivered_external_replies()?;
        assert_eq!(undeliv.len(), 1);
        assert!(
            undeliv[0].failed
                && undeliv[0]
                    .text
                    .contains("retired before completing request")
        );
        st.mark_external_reply_delivered(&undeliv[0].local_request_id)?;
    }

    let caller_b_ctrl = create_thread(&core_b, "B caller ctrl")?;
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "ctrl-req-1".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b_ctrl.clone(),
            share_id: share_ret.id.clone(),
            deadline_ms: chrono::Utc::now().timestamp_millis() + 600_000,
            state: "pending".into(),
        },
    )?;
    let ext_ctrl = crate::delegation::Caller::external_team(&c_b, &share_ret.id, "ctrl-req-1");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t_ret, "ctrl".into(), vec![], vec![], ext_ctrl, None)?;
        st.claim_queued(&t_ret, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t_ret, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": m.prompt}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t_ret, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t_ret, "item": {"id": "ctrl-rep", "threadId": t_ret, "kind": "assistant", "state": "complete", "text": "\x01".repeat(12 * 1024), "at": at}}))?;
        st.complete_requests(&t_ret, crate::model::Status::Idle, None)?;
    }
    assert_eq!(flush_reply_outbox_with(&core_a, &transport_a).await?, 1);
    let deadline = tokio::time::Instant::now() + WAIT;
    while core_b
        .state
        .store
        .lock()
        .has_pending_peers(&caller_b_ctrl)?
    {
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let hist_ctrl = format!("{:?}", core_b.state.store.lock().history(&caller_b_ctrl)?);
    assert!(hist_ctrl.contains("truncated") && hist_ctrl.contains("true"));

    // 4. Rollback fence proof (`user_version = 9` blocks PR 3b-1a/3b-1b `2..=8` while queued or undelivered).
    let uv = |c: &crate::app::Core| -> Result<i64> {
        Ok(c.state
            .store
            .lock()
            .conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))?)
    };
    let t_uv = create_thread(&core_b, "UV9 rollback proof")?;
    assert_eq!(uv(&core_b)?, 2);
    let c_id = super::ExternalCallerIdentity::peer(ep_a.id().to_string());
    let ext_uv = crate::delegation::Caller::external_team(&c_id, "s-uv9", "uv9-req-1");
    let local_rid = {
        let mut st = core_b.state.store.lock();
        st.enqueue_request(&t_uv, "work".into(), vec![], vec![], ext_uv, None)?
            .0
            .id
    };
    assert_eq!(uv(&core_b)?, 9);
    {
        let mut st = core_b.state.store.lock();
        st.claim_queued(&t_uv, Some(&local_rid))?;
        st.event(&json!({"kind": "modelItem", "threadId": t_uv, "item": {"type": "message", "id": local_rid, "role": "user", "content": [{"type": "input_text", "text": "work"}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t_uv, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t_uv, "item": {"id": "uv9-rep", "threadId": t_uv, "kind": "assistant", "state": "complete", "text": "done", "at": at}}))?;
        st.complete_requests(&t_uv, crate::model::Status::Idle, None)?;
    }
    assert_eq!(uv(&core_b)?, 9);
    core_b
        .state
        .store
        .lock()
        .mark_external_reply_delivered(&local_rid)?;
    assert_eq!(uv(&core_b)?, 2);

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn outbox_worker_retries_after_reconcile_and_db_errors_without_parking() -> Result<()> {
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
    let now = chrono::Utc::now().timestamp_millis();
    {
        let mut cfg_a = TeamPeersConfig::default();
        cfg_a.upsert(ep_b.id(), "Bob", vec![], vec![ep_addr_str(&ep_b)], now)?;
        cfg_a.save(dir_a.path(), &core_a.state.host)?;
        let mut cfg_b = TeamPeersConfig::default();
        cfg_b.upsert(ep_a.id(), "Alice", vec![], vec![ep_addr_str(&ep_a)], now)?;
        cfg_b.save(dir_b.path(), &core_b.state.host)?;
    }
    let t1 = create_thread(&core_a, "Worker retry thread")?;
    let caller_b = create_thread(&core_b, "Worker retry caller")?;
    let share = {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: t1.clone(),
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
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "worker-retry-1".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b.clone(),
            share_id: share.id.clone(),
            deadline_ms: now + 600_000,
            state: "pending".into(),
        },
    )?;
    let c_b = super::ExternalCallerIdentity::peer(ep_b.id().to_string());
    let ext = crate::delegation::Caller::external_team(&c_b, &share.id, "worker-retry-1");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t1, "ask".into(), vec![], vec![], ext, None)?;
        st.claim_queued(&t1, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": "ask"}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t1, "item": {"id": "wk-rep", "threadId": t1, "kind": "assistant", "state": "complete", "text": "Recovered by worker retry", "at": at}}))?;
        st.complete_requests(&t1, crate::model::Status::Idle, None)?;
    }
    let db_path = dir_a.path().join(super::db::DB_FILE);
    let backup = dir_a.path().join("team-sharing.sqlite.bak");
    {
        let mut db = TeamSharingDb::open(dir_a.path(), &core_a.state.host)?;
        for r in db.due_replies(i64::MAX)? {
            db.ack_reply(&r.request_id)?;
        }
    }
    fs_err::rename(&db_path, &backup)?;
    fs_err::create_dir(&db_path)?;
    request_outbox_reconcile(dir_a.path());
    assert!(!super::iroh_transport::should_park_outbox_worker(
        false,
        dir_a.path()
    ));
    assert!(!super::iroh_transport::should_park_outbox_worker(
        true,
        dir_a.path()
    ));

    let d_a = ep_a.dialer();
    let tr_a = IrohTeamTransport::new(
        dir_a.path().to_path_buf(),
        core_a.state.host.clone(),
        Arc::new(move || Some(d_a.clone())),
    );
    let tr_w = tr_a.clone();
    let (stop_tx, stop_rx) = tokio::sync::watch::channel(false);
    let worker = tokio::spawn(super::iroh_transport::run_reply_outbox_loop(
        core_a.clone(),
        move |_| tr_w.clone(),
        Duration::from_millis(25),
        stop_rx,
    ));
    tokio::time::sleep(Duration::from_millis(90)).await;
    fs_err::remove_dir(&db_path)?;
    fs_err::rename(&backup, &db_path)?;
    let deadline = tokio::time::Instant::now() + WAIT;
    loop {
        if format!("{:?}", core_b.state.store.lock().history(&caller_b)?)
            .contains("Recovered by worker retry")
            && super::iroh_transport::should_park_outbox_worker(true, dir_a.path())
        {
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "worker parked after transient DB/reconcile error instead of retrying and acking outbox"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }

    // 2. Let the worker finish its 25 ms sleep and genuinely PARK on `notify.notified().await`,
    //    then break `team-sharing.sqlite` and settle a new request: `enqueue_settled_external_replies`
    //    MUST wake the parked worker on open failure so it reconciles & delivers after DB recovery!
    tokio::time::sleep(Duration::from_millis(80)).await;
    let caller_b_2 = create_thread(&core_b, "Worker parked wake caller")?;
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "worker-retry-2".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b_2.clone(),
            share_id: share.id.clone(),
            deadline_ms: now + 600_000,
            state: "pending".into(),
        },
    )?;
    fs_err::rename(&db_path, &backup)?;
    fs_err::create_dir(&db_path)?;
    let ext2 = crate::delegation::Caller::external_team(&c_b, &share.id, "worker-retry-2");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t1, "ask2".into(), vec![], vec![], ext2, None)?;
        st.claim_queued(&t1, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": "ask2"}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t1, "item": {"id": "wk-rep-2", "threadId": t1, "kind": "assistant", "state": "complete", "text": "Recovered after parked open error", "at": at}}))?;
        st.complete_requests(&t1, crate::model::Status::Idle, None)?;
    }
    tokio::time::sleep(Duration::from_millis(80)).await;
    fs_err::remove_dir(&db_path)?;
    fs_err::rename(&backup, &db_path)?;
    let deadline = tokio::time::Instant::now() + WAIT;
    loop {
        if format!("{:?}", core_b.state.store.lock().history(&caller_b_2)?)
            .contains("Recovered after parked open error")
            && super::iroh_transport::should_park_outbox_worker(true, dir_a.path())
        {
            break;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "parked worker was not woken when enqueue_settled_external_replies failed to open DB"
        );
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    let _ = stop_tx.send(true);
    timeout(WAIT, worker).await??;

    // 2b. Concurrent enqueue failure AFTER reconciliation's source snapshot MUST NOT be
    //     overwritten when reconciliation finishes — `should_park_outbox_worker` stays false
    //     and the next flush recovers & delivers the concurrently settled reply without restart!
    let caller_b_conc = create_thread(&core_b, "Concurrent reconcile invalidation caller")?;
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "worker-retry-conc".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b_conc.clone(),
            share_id: share.id.clone(),
            deadline_ms: now + 600_000,
            state: "pending".into(),
        },
    )?;
    request_outbox_reconcile(dir_a.path());
    let (rec_hit, rec_go) = arm_before_reconcile_finish_gate(dir_a.path());
    let (core_r, tr_r) = (core_a.clone(), tr_a.clone());
    let rec_task = tokio::spawn(async move { flush_reply_outbox_with(&core_r, &tr_r).await });
    tokio::task::spawn_blocking(move || rec_hit.recv_timeout(WAIT)).await??;
    // Now reconciliation has already read its empty snapshot and released `store.lock()`;
    // break `team-sharing.sqlite` and settle a new request so `enqueue_settled_external_replies`
    // invalidates reconciliation concurrently, then restore DB and let the old reconcile finish!
    fs_err::rename(&db_path, &backup)?;
    fs_err::create_dir(&db_path)?;
    let ext_conc = crate::delegation::Caller::external_team(&c_b, &share.id, "worker-retry-conc");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t1, "ask-conc".into(), vec![], vec![], ext_conc, None)?;
        st.claim_queued(&t1, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": "ask-conc"}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t1, "item": {"id": "wk-rep-conc", "threadId": t1, "kind": "assistant", "state": "complete", "text": "Recovered concurrent invalidation", "at": at}}))?;
        st.complete_requests(&t1, crate::model::Status::Idle, None)?;
    }
    fs_err::remove_dir(&db_path)?;
    fs_err::rename(&backup, &db_path)?;
    let _ = rec_go.send(());
    assert_eq!(timeout(WAIT, rec_task).await???, 0);
    assert!(
        !super::iroh_transport::should_park_outbox_worker(true, dir_a.path()),
        "older reconciliation must never overwrite a concurrent enqueue invalidation"
    );
    assert_eq!(flush_reply_outbox_with(&core_a, &tr_a).await?, 1);
    let deadline = tokio::time::Instant::now() + WAIT;
    loop {
        if format!("{:?}", core_b.state.store.lock().history(&caller_b_conc)?)
            .contains("Recovered concurrent invalidation")
        {
            break;
        }
        assert!(tokio::time::Instant::now() < deadline);
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(super::iroh_transport::should_park_outbox_worker(
        true,
        dir_a.path()
    ));

    // 3. When `mark_external_reply_delivered` fails after DeliverResult, `flush_reply_outbox_with`
    //    must propagate Err AND retain the outbox row so a subsequent flush repairs `user_version`!
    let caller_b_3 = create_thread(&core_b, "Marker failure caller")?;
    TeamSharingDb::open(dir_b.path(), &core_b.state.host)?.upsert_request_route(
        &super::RemoteRequestRoute {
            request_id: "worker-retry-3".into(),
            peer_id: ep_a.id().to_string(),
            caller_thread_id: caller_b_3.clone(),
            share_id: share.id.clone(),
            deadline_ms: now + 600_000,
            state: "pending".into(),
        },
    )?;
    let ext3 = crate::delegation::Caller::external_team(&c_b, &share.id, "worker-retry-3");
    {
        let mut st = core_a.state.store.lock();
        let (m, _) = st.enqueue_request(&t1, "ask3".into(), vec![], vec![], ext3, None)?;
        st.claim_queued(&t1, Some(&m.id))?;
        st.event(&json!({"kind": "modelItem", "threadId": t1, "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": "ask3"}]}}))?;
        st.event(&json!({"kind": "status", "threadId": t1, "status": "running", "turn": true}))?;
        let at = st.now()?;
        st.event(&json!({"kind": "item", "threadId": t1, "item": {"id": "wk-rep-3", "threadId": t1, "kind": "assistant", "state": "complete", "text": "Marker retry reply", "at": at}}))?;
        st.complete_requests(&t1, crate::model::Status::Idle, None)?;
        st.conn.execute_batch(
            "CREATE TEMP TRIGGER fail_mark_deliv BEFORE UPDATE ON requests \
             WHEN json_extract(NEW.body,'$.externalReplyDelivered')=1 \
             BEGIN SELECT RAISE(ABORT, 'inject mark failure'); END;",
        )?;
    }
    assert!(
        flush_reply_outbox_with(&core_a, &tr_a).await.is_err(),
        "mark_external_reply_delivered failure must propagate from flush_reply_outbox_with"
    );
    assert_eq!(
        TeamSharingDb::open_if_exists_read_only(dir_a.path())?
            .unwrap()
            .due_replies(i64::MAX)?
            .len(),
        1,
        "outbox row must be retained when mark_external_reply_delivered fails"
    );
    assert_eq!(
        core_a
            .state
            .store
            .lock()
            .undelivered_external_replies()?
            .len(),
        1
    );
    core_a
        .state
        .store
        .lock()
        .conn
        .execute_batch("DROP TRIGGER fail_mark_deliv;")?;
    assert_eq!(flush_reply_outbox_with(&core_a, &tr_a).await?, 1);
    assert!(
        TeamSharingDb::open_if_exists_read_only(dir_a.path())?
            .unwrap()
            .due_replies(i64::MAX)?
            .is_empty()
    );
    assert!(
        core_a
            .state
            .store
            .lock()
            .undelivered_external_replies()?
            .is_empty()
    );

    ep_b.shut(Close::restarting()).await;
    ep_a.shut(Close::restarting()).await;
    Ok(())
}
