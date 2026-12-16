use std::{
    collections::{BTreeSet, HashSet},
    future::Future,
    pin::Pin,
    sync::{Arc, OnceLock},
};

use anyhow::Result;
use parking_lot::Mutex;
use river_pilot_harness::tools::BoxFuture;
use rusqlite::params;
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::{
    action::{Action, Actor},
    app::Core,
    artifact_shares::{is_flags_blocked_for_sharing, is_thread_blocked_for_sharing},
    briefs,
    delegation::{Caller, RequestState},
    handoff::require_peer_supports_flags,
    link::{
        self,
        serve::{PeerFlagFilter, allow_share_event, filter_hello_capabilities},
        wire::{ClientId, Hello, LINK_LEVEL, PROTOCOL, Role},
    },
    model::{Placement, Status, Thread, Workspace},
    modules::{ExtensionModule, register},
    peers::{Peer, Session},
    provider::{Connect, PresetTeam, parse as parse_preset, presets},
    search,
    session::{CallPolicy, Request, handle_in_with_policy},
    snapshot,
    store::Store,
    team_sharing::{
        AclRecipient, AudienceKind, CONFIG_FILE, DB_FILE, DirectoryPeer, DirectoryShare, EVENT,
        LOCAL_ONLY_FLAG, RecipientKind, RemoteRequestRoute, RemoteRoute, SharePermission,
        ShareTargetKind, TeamDirectory, TeamReplyOutboxEntry, TeamSharingConfig, TeamSharingDb,
        UpsertShareInput, blocking_move_state, clear_blocking_move_state, db_path, directories,
        filter_shareable_warp_threads, is_local_only, on_clear_local_history, on_thread_purged,
        preflight_share_thread, reconcile_host_identity,
    },
};

fn workspace(root: &std::path::Path) -> Workspace {
    Workspace {
        cwd: root.to_string_lossy().into_owned(),
        repository: None,
        branch: None,
        head: None,
        dirty: false,
        observed_at: String::new(),
        remote: None,
    }
}

fn user_version(store: &Store) -> Result<i64> {
    Ok(store
        .conn
        .query_row("PRAGMA user_version", [], |r| r.get(0))?)
}

#[test]
fn config_defaults_roundtrip_strict_and_disjoint_from_internal_team_toml() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let cfg_path = dir.path().join("config.toml");

    // Missing file returns off-by-default settings.
    let defaults = TeamSharingConfig::load(&cfg_path)?;
    assert_eq!(defaults.iroh_enabled, None);
    assert!(!defaults.hosted_directory_enabled);
    assert!(defaults.require_approval);
    assert!(!defaults.iroh_active(false));
    assert!(defaults.iroh_active(true));

    // Explicit false stays off even when shares exist; explicit true is on.
    let disabled = TeamSharingConfig {
        iroh_enabled: Some(false),
        hosted_directory_enabled: false,
        require_approval: true,
    };
    assert!(!disabled.iroh_active(true));
    assert!(
        TeamSharingConfig {
            iroh_enabled: Some(true),
            ..disabled
        }
        .iroh_active(false)
    );

    // Sibling team.toml does not collide with team-sharing.toml.
    let internal_team = dir.path().join("team.toml");
    fs_err::write(
        &internal_team,
        "enabled = true\nrelay = \"wss://example.test\"\n",
    )?;
    assert_eq!(TeamSharingConfig::load(&cfg_path)?, defaults);

    let saved = TeamSharingConfig {
        iroh_enabled: Some(false),
        hosted_directory_enabled: true,
        require_approval: false,
    };
    saved.save(&cfg_path)?;
    let raw = fs_err::read_to_string(dir.path().join(CONFIG_FILE))?;
    assert!(raw.contains("irohEnabled = false"), "{raw}");
    assert!(raw.contains("hostedDirectoryEnabled = true"), "{raw}");
    assert!(raw.contains("requireApproval = false"), "{raw}");
    assert_eq!(TeamSharingConfig::load(&cfg_path)?, saved);
    assert_eq!(
        fs_err::read_to_string(&internal_team)?,
        "enabled = true\nrelay = \"wss://example.test\"\n"
    );

    // deny_unknown_fields rejects unknown keys.
    fs_err::write(dir.path().join(CONFIG_FILE), "unknownKey = true\n")?;
    assert!(TeamSharingConfig::load(&cfg_path).is_err());
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn sidecar_db_crud_constraints_monotonic_versions_and_lifecycle_hooks() -> Result<()> {
    let root = tempfile::tempdir()?;
    let host_a = "host-alpha";
    let host_b = "host-beta";

    // Off-by-default: opening Core never creates team-sharing.sqlite.
    {
        let _core = crate::session_tests::core_at(root.path())?;
    }
    assert!(!db_path(root.path()).exists());
    assert!(!reconcile_host_identity(root.path(), host_a)?);
    assert!(!db_path(root.path()).exists());

    // Sibling team.sqlite stays completely untouched by all team-sharing hooks.
    let sibling_internal_db = root.path().join("team.sqlite");
    fs_err::write(&sibling_internal_db, b"internal-team-db-sentinel")?;

    let mut db = TeamSharingDb::open(root.path(), host_a)?;
    assert_eq!(db.host_id()?.as_deref(), Some(host_a));
    assert_eq!(db.share_set_version()?, 0);
    assert_eq!(db.applied_version()?, 0);
    assert!(!db.has_any_shares()?);

    // Create thread share with email ACL (normalized & deduplicated).
    let s1 = db.upsert_share(UpsertShareInput {
        id: None,
        target_kind: ShareTargetKind::Thread,
        target_id: "thread-1".into(),
        host_ids: vec![host_a.into()],
        audience_kind: AudienceKind::Emails,
        permission: SharePermission::Write,
        writes_paused: false,
        acl: vec![
            AclRecipient {
                kind: RecipientKind::Email,
                id: "  User@Example.COM ".into(),
            },
            AclRecipient {
                kind: RecipientKind::Email,
                id: "user@example.com".into(),
            },
        ],
    })?;
    assert_eq!(s1.version, 1);
    assert_eq!(db.share_set_version()?, 1);
    assert_eq!(s1.acl.len(), 1);
    assert_eq!(s1.acl[0].id, "user@example.com");
    assert!(db.has_any_shares()?);

    // Reject incompatible ACL kind, empty ACL for Emails/Peers, and empty host_ids.
    assert!(
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Warp,
            target_id: "warp-bad".into(),
            host_ids: vec![host_a.into()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: vec![AclRecipient {
                kind: RecipientKind::Peer,
                id: "peer-1".into(),
            }],
        })
        .is_err()
    );
    assert!(
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: "thread-empty-acl".into(),
            host_ids: vec![host_a.into()],
            audience_kind: AudienceKind::Emails,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: Vec::new(),
        })
        .is_err()
    );
    assert!(
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: "thread-empty-hosts".into(),
            host_ids: Vec::new(),
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: Vec::new(),
        })
        .is_err()
    );

    // Update same target preserves id & created_at_ms, deduplicates host_ids, advances version.
    let s1_updated = db.upsert_share(UpsertShareInput {
        id: None,
        target_kind: ShareTargetKind::Thread,
        target_id: "thread-1".into(),
        host_ids: vec![host_a.into(), format!(" {host_a} "), host_b.into()],
        audience_kind: AudienceKind::Peers,
        permission: SharePermission::Write,
        writes_paused: false,
        acl: vec![AclRecipient {
            kind: RecipientKind::Peer,
            id: "peer-xyz".into(),
        }],
    })?;
    assert_eq!(s1_updated.id, s1.id);
    assert_eq!(s1_updated.created_at_ms, s1.created_at_ms);
    assert_eq!(s1_updated.version, 2);
    assert_eq!(s1_updated.host_ids, vec![host_a, host_b]);
    assert_eq!(s1_updated.acl.len(), 1);
    assert_eq!(s1_updated.acl[0].kind, RecipientKind::Peer);

    // Pause writes advances share_set_version.
    let paused = db.set_writes_paused(&s1.id, true)?.unwrap();
    assert!(paused.writes_paused);
    assert_eq!(paused.version, 3);
    assert_eq!(db.share_set_version()?, 3);

    // Activity, routes, request routes, reply outbox, monotonic applied_version.
    db.set_applied_version(42)?;
    db.set_applied_version(10)?;
    assert_eq!(db.applied_version()?, 42);
    db.record_share_read(&s1.id, 1000)?;
    db.record_share_request(&s1.id, "peer-xyz", 2000)?;
    let act = db.get_share_activity(&s1.id)?.unwrap();
    assert_eq!(act.last_read_at_ms, Some(1000));
    assert_eq!(act.last_request_at_ms, Some(2000));
    assert_eq!(act.last_request_peer.as_deref(), Some("peer-xyz"));

    db.upsert_remote_route(&RemoteRoute {
        namespace: "ns-1".into(),
        root_share_id: "rs-1".into(),
        version: 1,
        object_kind: "thread".into(),
        object_id: "thread-2".into(),
        owner_id: "owner-1".into(),
        host_id: "remote-host".into(),
        expires_at_ms: 5000,
    })?;
    assert_eq!(db.list_remote_routes("ns-1")?.len(), 1);
    assert_eq!(db.prune_expired_routes(4999)?, 0);
    assert_eq!(db.prune_expired_routes(5000)?, 1);
    assert!(db.list_remote_routes("ns-1")?.is_empty());

    db.upsert_request_route(&RemoteRequestRoute {
        request_id: "req-1".into(),
        peer_id: "peer-xyz".into(),
        caller_thread_id: "thread-2".into(),
        share_id: s1.id.clone(),
        deadline_ms: 9000,
        state: "pending".into(),
    })?;
    assert_eq!(
        db.get_request_route("req-1")?.unwrap().caller_thread_id,
        "thread-2"
    );
    assert!(db.delete_request_route("req-1")?);
    assert!(db.get_request_route("req-1")?.is_none());

    db.enqueue_reply(&TeamReplyOutboxEntry {
        request_id: "req-out".into(),
        peer_id: "peer-xyz".into(),
        payload_json: r#"{"ok":true}"#.into(),
        attempts: 0,
        next_retry_ms: 100,
        deadline_ms: 9999,
    })?;
    assert_eq!(db.due_replies(100)?.len(), 1);
    assert!(db.mark_reply_attempt("req-out", 500)?);
    assert!(db.due_replies(499)?.is_empty());
    assert_eq!(db.due_replies(500)?[0].attempts, 1);

    // Move-blocking state sees active share + unsent outbox.
    assert_eq!(blocking_move_state(root.path())?.len(), 2);
    assert!(db.ack_reply("req-out")?);

    // Unconditional revoke by share_id removes share, cascades ACL, clears activity, writes tombstone.
    let rev = db.revoke_share(&s1.id)?.unwrap();
    assert_eq!(rev.target_kind, ShareTargetKind::Thread);
    assert_eq!(rev.target_id, "thread-1");
    assert_eq!(rev.revoked_version, 4);
    assert!(db.get_share(&s1.id)?.is_none());
    assert!(db.get_share_activity(&s1.id)?.is_none());
    assert_eq!(
        db.get_revocation(ShareTargetKind::Thread, "thread-1")?
            .unwrap()
            .revoked_version,
        4
    );

    // Re-sharing advances monotonically past revoked_version.
    let s2 = db.upsert_share(UpsertShareInput {
        id: None,
        target_kind: ShareTargetKind::Thread,
        target_id: "thread-2".into(),
        host_ids: vec![host_a.into()],
        audience_kind: AudienceKind::Org,
        permission: SharePermission::Read,
        writes_paused: false,
        acl: Vec::new(),
    })?;
    assert_eq!(s2.version, 5);
    db.upsert_request_route(&RemoteRequestRoute {
        request_id: "req-purge".into(),
        peer_id: "peer-1".into(),
        caller_thread_id: "thread-2".into(),
        share_id: s2.id.clone(),
        deadline_ms: 9999,
        state: "pending".into(),
    })?;
    drop(db);

    // Thread purge revokes thread share and cleans request routes.
    on_thread_purged(root.path(), "thread-2")?;
    {
        let db = TeamSharingDb::open_if_exists(root.path())?.unwrap();
        assert!(db.get_share(&s2.id)?.is_none());
        assert!(db.get_request_route("req-purge")?.is_none());
        assert_eq!(db.share_set_version()?, 6);
    }

    // History clear (keep_host_identity = true) wipes rows while keeping host_id and advancing monotonic version.
    {
        let mut db = TeamSharingDb::open(root.path(), host_a)?;
        let _ = db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Warp,
            target_id: "warp-1".into(),
            host_ids: vec![host_a.into()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: Vec::new(),
        })?;
    }
    on_clear_local_history(root.path(), true)?;
    {
        let db = TeamSharingDb::open_if_exists(root.path())?.unwrap();
        assert!(!db.has_any_shares()?);
        assert_eq!(db.host_id()?.as_deref(), Some(host_a));
        assert!(db.share_set_version()? >= 8);
    }
    assert_eq!(
        fs_err::read(&sibling_internal_db)?,
        b"internal-team-db-sentinel"
    );

    // Snapshot excludes team-sharing.sqlite and team-sharing.toml.
    let cfg_dir = tempfile::tempdir()?;
    let cfg_path = cfg_dir.path().join("config.toml");
    fs_err::write(&cfg_path, "")?;
    TeamSharingConfig::default().save(&cfg_path)?;
    let archive_path = cfg_dir.path().join("snap.tar.zst");
    {
        let store = Store::open(root.path())?;
        let mut noop = |_: &str| {};
        snapshot::write(
            &store.conn,
            root.path(),
            &cfg_path,
            &store.host,
            "0.1.0-test",
            "/tmp",
            Vec::new(),
            "",
            &archive_path,
            &mut noop,
        )?;
    }
    let file = fs_err::File::open(&archive_path)?;
    let mut tar = tar::Archive::new(zstd::Decoder::new(file)?);
    let entries: Vec<String> = tar
        .entries()?
        .map(|e| Ok(e?.path()?.to_string_lossy().into_owned()))
        .collect::<Result<_>>()?;
    assert!(!entries.iter().any(|p| p.contains(DB_FILE)), "{entries:?}");
    assert!(
        !entries.iter().any(|p| p.contains(CONFIG_FILE)),
        "{entries:?}"
    );

    // Clear move entries writes revocation tombstones when clearing shares.
    {
        let mut db = TeamSharingDb::open(root.path(), host_a)?;
        let _ = db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Warp,
            target_id: "warp-move".into(),
            host_ids: vec![host_a.into()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Read,
            writes_paused: false,
            acl: Vec::new(),
        })?;
    }
    assert!(!clear_blocking_move_state(root.path())?.is_empty());
    assert!(blocking_move_state(root.path())?.is_empty());
    assert!(
        TeamSharingDb::open_if_exists(root.path())?
            .unwrap()
            .get_revocation(ShareTargetKind::Warp, "warp-move")?
            .is_some(),
        "clear_move_entries must record revocation tombstones"
    );

    // Corrupt sidecar never prevents daemon State::new startup (best-effort warn).
    let corrupt_dir = tempfile::tempdir()?;
    fs_err::write(db_path(corrupt_dir.path()), b"not-a-valid-sqlite-database")?;
    {
        let _restarted = crate::session_tests::core_at(corrupt_dir.path())?;
    }

    // Host-identity replacement wipes stale sidecar (both direct and via State::new startup).
    assert!(!reconcile_host_identity(root.path(), host_a)?);
    assert!(db_path(root.path()).exists());
    assert!(reconcile_host_identity(root.path(), host_b)?);
    assert!(!db_path(root.path()).exists());

    // State::new automatically clears a sidecar belonging to a replaced host id.
    let _ = TeamSharingDb::open(root.path(), "old-replaced-host")?;
    assert!(db_path(root.path()).exists());
    {
        let _restarted = crate::session_tests::core_at(root.path())?;
    }
    assert!(
        !db_path(root.path()).exists(),
        "State::new must wipe stale team-sharing.sqlite on host-identity mismatch"
    );

    // Full reset (keep_host_identity = false) removes sidecar completely.
    let _ = TeamSharingDb::open(root.path(), host_b)?;
    assert!(db_path(root.path()).exists());
    on_clear_local_history(root.path(), false)?;
    assert!(!db_path(root.path()).exists());
    assert_eq!(
        fs_err::read(&sibling_internal_db)?,
        b"internal-team-db-sentinel"
    );
    Ok(())
}

/// Test-only extension module that grants a specific caller thread a restricted
/// `readable_threads` scope containing both a normal thread and a `local_only`
/// thread (simulating a shared warp containing a `local_only` member).
type RestrictedScope = Mutex<Option<(String, HashSet<String>)>>;
static RESTRICTED_SCOPE: OnceLock<RestrictedScope> = OnceLock::new();

struct RestrictedScopeTestModule;
impl ExtensionModule for RestrictedScopeTestModule {
    fn id(&self) -> &'static str {
        "test-local-only-restricted-brief-scope"
    }

    fn readable_threads(&self, _store: &Store, caller: &str) -> Result<Option<HashSet<String>>> {
        let guard = RESTRICTED_SCOPE.get_or_init(|| Mutex::new(None)).lock();
        Ok(guard
            .as_ref()
            .filter(|(c, _)| c == caller)
            .map(|(_, set)| set.clone()))
    }
}

struct StubPeerSession {
    capabilities: Vec<String>,
}
impl Session for StubPeerSession {
    fn request(
        &self,
        _request: Request,
    ) -> Pin<Box<dyn Future<Output = Result<Value>> + Send + '_>> {
        Box::pin(async { Ok(Value::Null) })
    }
    fn connected(&self) -> bool {
        true
    }
    fn state(&self) -> Value {
        json!({"state": "connected", "daemon": {"capabilities": self.capabilities}})
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn local_only_revert_fail_on_search_peer_sync_briefs_and_sharing() -> Result<()> {
    static REG: OnceLock<()> = OnceLock::new();
    REG.get_or_init(|| {
        register(Arc::new(RestrictedScopeTestModule)).expect("register restricted test module");
    });

    let (root, core) = crate::session_tests::core()?;
    let host = core.state.host.clone();

    let visible_id = Uuid::new_v4().to_string();
    let local_id = Uuid::new_v4().to_string();
    let caller_id = Uuid::new_v4().to_string();
    {
        let mut store = core.state.store.lock();
        assert_eq!(user_version(&store)?, 2);
        store.create(&visible_id, "Visible Thread", workspace(root.path()))?;
        store.create(&local_id, "Local Secret Thread", workspace(root.path()))?;
        store.create(&caller_id, "Scoped Reader", workspace(root.path()))?;
        for (tid, item_id, text) in [
            (&visible_id, "v-item", "quantum_marker public work"),
            (&local_id, "l-item", "quantum_marker local secret"),
        ] {
            store.event(&json!({
                "threadId": tid,
                "kind": "item",
                "item": {"id": item_id, "threadId": tid, "kind": "assistant", "state": "complete", "text": text}
            }))?;
        }
        while !store.index_search_batch(100)? {}
    }

    // Create a team share AND a queued ExternalTeam request on local_id BEFORE setting local_only
    // to prove Action::SetFlag immediately revokes the share AND cancels pending external requests.
    let pre_share = {
        let mut db = TeamSharingDb::open(root.path(), &host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: local_id.clone(),
            host_ids: vec![host.clone()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: Vec::new(),
        })?
    };
    {
        let mut store = core.state.store.lock();
        let _ = store.enqueue_request(
            &local_id,
            "Queued external ask before local_only".into(),
            Vec::new(),
            Vec::new(),
            Caller::ExternalTeam {
                peer_id: "peer-1".into(),
                share_id: pre_share.id.clone(),
                request_id: "ext-pre-flag".into(),
                email: None,
                company_domain: None,
                verified_org: true,
            },
            None,
        )?;
        assert_eq!(user_version(&store)?, 6);
    }

    // Enable core OSS `local_only` flag via Action::SetFlag without any extension module owning it.
    handle_in_with_policy(
        &core,
        Actor::User,
        Request::Act {
            action: Action::SetFlag {
                id: local_id.clone(),
                flag: LOCAL_ONLY_FLAG.into(),
                enabled: true,
            },
        },
        None,
        CallPolicy::default(),
    )
    .await?;

    // Enabling `local_only` immediately revoked the existing team share, canceled queued
    // ExternalTeam requests, AND keeps `user_version` at 6 while any `local_only` thread
    // persists so a pre-Team (`2..=5`) binary cannot open the DB and leak `local_only` briefs.
    assert!(
        TeamSharingDb::open_if_exists(root.path())?
            .unwrap()
            .get_share(&pre_share.id)?
            .is_none()
    );
    {
        let mut store = core.state.store.lock();
        assert!(store.requests(&local_id, RequestState::Queued)?.is_empty());
        assert_eq!(user_version(&store)?, 6);
        // Defense in depth: enqueue_request refuses ExternalTeam on local_only threads.
        assert!(
            store
                .enqueue_request(
                    &local_id,
                    "Blocked ask".into(),
                    Vec::new(),
                    Vec::new(),
                    Caller::ExternalTeam {
                        peer_id: "peer-1".into(),
                        share_id: pre_share.id.clone(),
                        request_id: "ext-blocked".into(),
                        email: None,
                        company_domain: None,
                        verified_org: true,
                    },
                    None,
                )
                .is_err()
        );
    }
    // `local_only` is recognized in pure OSS, NOT advertised as peer-replicable.
    crate::modules::require_recognized_flags(&BTreeSet::from([LOCAL_ONLY_FLAG.to_owned()]))?;
    assert!(!crate::modules::supported_thread_flags().contains(LOCAL_ONLY_FLAG));

    // Create briefs on both threads.
    let (visible_brief_id, local_brief_id) = {
        let mut store = core.state.store.lock();
        let vb = store.create_brief(
            &visible_id,
            json!({"title": "Visible Brief", "summary": "Public summary", "text": "Public body"}),
        )?;
        let lb = store.create_brief(
            &local_id,
            json!({"title": "Local Brief", "summary": "Secret summary", "text": "Secret body"}),
        )?;
        (
            vb["id"].as_str().unwrap().to_owned(),
            lb["id"].as_str().unwrap().to_owned(),
        )
    };

    // Forking a `local_only` thread inherits `local_only`.
    let forked = core.state.store.lock().fork(&local_id, None)?;
    assert!(is_local_only(&forked));

    // --- 1. REVERT-FAIL: Search ---
    {
        let archive = core.state.archive.lock();
        let req = search::Request {
            query: "quantum_marker".into(),
            context: 8,
            sort: search::Sort::Relevance,
            owned: true,
            limit: None,
            tool_output: None,
        };
        let local_user_hits = search::run(&archive, &req)?;
        let local_ids: Vec<&str> = local_user_hits["groups"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|g| g["threadId"].as_str())
            .collect();
        assert!(local_ids.contains(&visible_id.as_str()));
        assert!(local_ids.contains(&local_id.as_str()));

        let external_hits = search::run_excluding_local_only(&archive, &req)?;
        let ext_ids: Vec<&str> = external_hits["groups"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|g| g["threadId"].as_str())
            .collect();
        assert_eq!(ext_ids, vec![visible_id.as_str()]);
    }

    // Even a peer claiming `thread_flag:local_only` in CallPolicy MUST NOT see `local_only`!
    let claiming_peer_policy = CallPolicy {
        require_simulator_probe: false,
        peer_supports_thread_flags: true,
        peer_supported_flags: BTreeSet::from([LOCAL_ONLY_FLAG.to_owned(), "private".to_owned()]),
    };
    let peer = Actor::Peer("claiming-peer".into());

    let peer_search = handle_in_with_policy(
        &core,
        peer.clone(),
        Request::Backend {
            method: "search_threads".into(),
            params: json!({"query": "quantum_marker", "owned": true}),
        },
        None,
        claiming_peer_policy.clone(),
    )
    .await?;
    let peer_search_ids: Vec<&str> = peer_search["groups"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|g| g["threadId"].as_str())
        .collect();
    assert_eq!(peer_search_ids, vec![visible_id.as_str()]);

    // Local user calling search_threads via session still sees local_only threads.
    let user_search = handle_in_with_policy(
        &core,
        Actor::User,
        Request::Backend {
            method: "search_threads".into(),
            params: json!({"query": "quantum_marker", "owned": true}),
        },
        None,
        CallPolicy::default(),
    )
    .await?;
    let user_ids: Vec<&str> = user_search["groups"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|g| g["threadId"].as_str())
        .collect();
    assert!(user_ids.contains(&visible_id.as_str()));
    assert!(user_ids.contains(&local_id.as_str()));

    // --- 2. REVERT-FAIL: Peer replication / sync / PeerFlagFilter / handoff ---
    crate::projector::backfill(&core)?;
    core.state.directory_compared.send_replace(true);
    let snap = handle_in_with_policy(
        &core,
        peer.clone(),
        Request::Snapshot,
        None,
        claiming_peer_policy.clone(),
    )
    .await?;
    let snap_ids: Vec<&str> = snap["threads"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["id"].as_str())
        .collect();
    assert!(snap_ids.contains(&visible_id.as_str()));
    assert!(!snap_ids.contains(&local_id.as_str()));
    assert!(!snap_ids.contains(&forked.id.as_str()));

    let dir_pull = handle_in_with_policy(
        &core,
        peer.clone(),
        Request::Pull {
            call: "directory".into(),
            args: json!({}),
            bulk: true,
        },
        None,
        claiming_peer_policy.clone(),
    )
    .await?;
    let dir_text = dir_pull.to_string();
    assert!(dir_text.contains(&visible_id));
    assert!(!dir_text.contains(&local_id));

    // PeerFlagFilter drops local_only thread events & emits threadDeleted even if peer claims local_only.
    let mut flag_filter = PeerFlagFilter::new(host.clone());
    let local_thread = core.state.store.lock().thread(&local_id)?;
    let update_line: Arc<str> = serde_json::to_string(&crate::session::Frame::Event {
        event: "river-pilot-event".into(),
        payload: json!({"kind": "thread", "threadId": local_id, "thread": local_thread}),
        from: None,
    })?
    .into();
    let filtered = flag_filter
        .filter(
            update_line,
            true,
            &claiming_peer_policy.peer_supported_flags,
        )
        .expect("transition must emit threadDeleted purge");
    assert!(filtered.contains(r#""kind":"threadDeleted""#), "{filtered}");
    assert!(!link::peer_allows_flags(
        &claiming_peer_policy.peer_supported_flags,
        &BTreeSet::from([LOCAL_ONLY_FLAG.to_owned()])
    ));

    // Handoff refuses local_only even if the remote peer advertises thread_flag:local_only.
    let claiming_peer_obj = Peer::new(
        "remote-host".into(),
        "remote".into(),
        Arc::new(StubPeerSession {
            capabilities: vec![
                link::THREAD_FLAGS.into(),
                link::thread_flag_capability(LOCAL_ONLY_FLAG),
            ],
        }),
    );
    assert!(
        require_peer_supports_flags(
            &claiming_peer_obj,
            &BTreeSet::from([LOCAL_ONLY_FLAG.to_owned()])
        )
        .is_err()
    );

    // --- 3. REVERT-FAIL: Brief listing & reading (peer + restricted agent briefs::read_for) ---
    let peer_plans = handle_in_with_policy(
        &core,
        peer.clone(),
        Request::Workflow {
            thread_id: String::new(),
            operation: "plans".into(),
            input: Some(json!({"local": true, "summaries": true})),
        },
        None,
        claiming_peer_policy.clone(),
    )
    .await?;
    let plan_ids: Vec<&str> = peer_plans["plans"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|p| p["id"].as_str())
        .collect();
    assert!(plan_ids.contains(&visible_brief_id.as_str()));
    assert!(!plan_ids.contains(&local_brief_id.as_str()));

    assert!(
        handle_in_with_policy(
            &core,
            peer.clone(),
            Request::Workflow {
                thread_id: String::new(),
                operation: "plan".into(),
                input: Some(json!({"local": true, "id": local_brief_id})),
            },
            None,
            claiming_peer_policy.clone(),
        )
        .await
        .is_err()
    );

    // Restricted agent via briefs::read_for whose warp scope includes BOTH threads:
    // local_only brief MUST still be hidden from listing AND refused on direct read.
    struct ScopeReset;
    impl Drop for ScopeReset {
        fn drop(&mut self) {
            *RESTRICTED_SCOPE.get_or_init(|| Mutex::new(None)).lock() = None;
        }
    }
    {
        *RESTRICTED_SCOPE.get_or_init(|| Mutex::new(None)).lock() = Some((
            caller_id.clone(),
            HashSet::from([visible_id.clone(), local_id.clone()]),
        ));
        let _guard = ScopeReset;
        let listed = briefs::read_for(&core, Some(&caller_id), json!({})).await?;
        let listed_ids: Vec<&str> = listed["briefs"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|b| b["id"].as_str())
            .collect();
        assert_eq!(listed_ids, vec![visible_brief_id.as_str()]);
        assert!(
            briefs::read_for(&core, Some(&caller_id), json!({"id": visible_brief_id}))
                .await
                .is_ok()
        );
        assert!(
            briefs::read_for(&core, Some(&caller_id), json!({"id": local_brief_id}))
                .await
                .is_err()
        );
    }

    // --- 4. REVERT-FAIL: Sharing preflight (artifact shares + team sharing + warp filtering) ---
    let visible_thread = core.state.store.lock().thread(&visible_id)?;
    let local_thread = core.state.store.lock().thread(&local_id)?;
    assert!(!is_thread_blocked_for_sharing(&visible_thread));
    assert!(is_thread_blocked_for_sharing(&local_thread));
    assert!(is_flags_blocked_for_sharing(&BTreeSet::from([
        LOCAL_ONLY_FLAG.to_owned()
    ])));
    assert!(preflight_share_thread(&visible_thread).is_ok());
    assert!(preflight_share_thread(&local_thread).is_err());

    let warp_members: Vec<Thread> =
        filter_shareable_warp_threads(vec![visible_thread.clone(), local_thread.clone()]);
    assert_eq!(warp_members.len(), 1);
    assert_eq!(warp_members[0].id, visible_id);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
async fn external_team_caller_user_version_6_fence_and_rollback_proof() -> Result<()> {
    // Pre-Team schema & Caller deserializer (accepts only user_version 2..=5 and User|Thread|Team).
    #[derive(Debug, Deserialize)]
    #[serde(tag = "kind", rename_all = "snake_case")]
    #[allow(dead_code)]
    enum PreTeamCaller {
        User,
        Thread { thread: String },
        Team { conversation: String },
    }
    #[derive(Debug, Deserialize)]
    #[serde(rename_all = "camelCase")]
    #[allow(dead_code)]
    struct PreTeamWorkRequest {
        id: String,
        caller: PreTeamCaller,
    }
    let pre_team_open = |root: &std::path::Path| -> Result<Vec<PreTeamWorkRequest>> {
        let conn = rusqlite::Connection::open(root.join("threads.sqlite"))?;
        let ver: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        anyhow::ensure!(
            (2..=5).contains(&ver),
            "Unsupported thread database version {ver}; pre-Team binary refuses to open"
        );
        let mut stmt = conn.prepare("SELECT body FROM requests")?;
        let rows: Vec<String> = stmt
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        rows.into_iter()
            .map(|raw| Ok(serde_json::from_str::<PreTeamWorkRequest>(&raw)?))
            .collect()
    };

    let root = tempfile::tempdir()?;
    let mut store = Store::open(root.path())?;
    assert_eq!(user_version(&store)?, 2);
    assert!(pre_team_open(root.path()).is_ok());

    let tid = Uuid::new_v4().to_string();
    store.create(&tid, "Shared Thread", workspace(root.path()))?;
    let ext_caller = Caller::ExternalTeam {
        peer_id: "peer-1".into(),
        share_id: "share-1".into(),
        request_id: "ext-req-1".into(),
        email: None,
        company_domain: None,
        verified_org: true,
    };

    // Failure injection: if user_version=6 sync fails, enqueue rolls back atomically.
    crate::store::fail_next_flag_schema_sync(true);
    let failed_enqueue = store.enqueue_request(
        &tid,
        "Prompt".into(),
        Vec::new(),
        Vec::new(),
        ext_caller.clone(),
        None,
    );
    assert!(failed_enqueue.is_err());
    assert_eq!(user_version(&store)?, 2);
    assert!(store.requests(&tid, RequestState::Queued)?.is_empty());

    // Enqueue ExternalTeam request -> bumps user_version to 6 atomically with camelCase fields.
    let (msg1, _) = store.enqueue_request(
        &tid,
        "External ask 1".into(),
        Vec::new(),
        Vec::new(),
        ext_caller.clone(),
        None,
    )?;
    assert_eq!(user_version(&store)?, 6);
    let raw_req: String =
        store
            .conn
            .query_row("SELECT body FROM requests WHERE id=?1", [&msg1.id], |r| {
                r.get(0)
            })?;
    let raw_val: Value = serde_json::from_str(&raw_req)?;
    assert_eq!(raw_val["caller"]["kind"], "external_team");
    assert_eq!(raw_val["caller"]["peerId"], "peer-1");
    assert_eq!(raw_val["caller"]["shareId"], "share-1");
    assert_eq!(raw_val["caller"]["requestId"], "ext-req-1");
    // Pre-Team binary MUST refuse to open while ExternalTeam request exists.
    assert!(pre_team_open(root.path()).is_err());

    // EXPLAIN QUERY PLAN verifies partial index requests_external_team is used.
    let plan: Vec<String> = store
        .conn
        .prepare(
            "EXPLAIN QUERY PLAN
             SELECT EXISTS(
                 SELECT 1 FROM requests
                 WHERE json_extract(body,'$.caller.kind')='external_team'
             )",
        )?
        .query_map([], |r| r.get(3))?
        .collect::<rusqlite::Result<_>>()?;
    assert!(
        plan.iter().any(|d| d.contains("requests_external_team")),
        "fence query must use requests_external_team partial index: {plan:?}"
    );

    // Move request to active and reopen Store -> accepts v6, preserves ExternalTeam on resume,
    // and treats caller as non-human.
    store.claim_queued(&tid, Some(&msg1.id))?;
    store.event(&json!({
        "kind": "modelItem",
        "threadId": tid,
        "item": {"type": "message", "id": msg1.id, "role": "user", "content": [{"type": "input_text", "text": msg1.prompt}]}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
    assert_eq!(store.current_caller(&tid)?, Some(ext_caller.clone()));
    assert!(!store.human_recipient(&tid)?);
    assert!(!store.human_attention(&tid, Status::Idle)?);

    drop(store);
    let mut store = Store::open(root.path())?;
    assert_eq!(user_version(&store)?, 6);
    assert_eq!(store.current_caller(&tid)?, Some(ext_caller.clone()));
    // Resume preserves Caller::ExternalTeam (never falls back to Caller::User).
    let (resumed_msg, _) = store.enqueue_resume(&tid, Uuid::new_v4().to_string())?;
    let queued = store.requests(&tid, RequestState::Queued)?;
    assert_eq!(queued.len(), 1);
    assert_eq!(queued[0].id, resumed_msg.id);
    assert_eq!(queued[0].caller, ext_caller);

    // Activate an artifact_shares row (fence = 5) alongside ExternalTeam (fence = 6).
    store.conn.execute(
        "INSERT INTO artifact_shares(
            id, host, thread_id, provider, source_key, target_kind, target_ref,
            title, audience_kind, state, updated_at
        ) VALUES(?1,?2,?3,'gist','sk1','plan','p1','T','org','active','2026-01-01T00:00:00Z')",
        params!["share-art-1", &store.host, &tid],
    )?;
    store.sync_flag_schema_version()?;
    assert_eq!(
        user_version(&store)?,
        6,
        "ExternalTeam fence 6 must dominate artifact_shares fence 5"
    );

    // Settle the active + resume ExternalTeam requests by finishing the turn.
    let mut t = store.thread(&tid)?;
    t.queue_paused = false;
    store.save_thread(&t)?;
    store.claim_queued(&tid, Some(&resumed_msg.id))?;
    store.event(&json!({
        "kind": "modelItem",
        "threadId": tid,
        "item": {"type": "message", "id": resumed_msg.id, "role": "user", "content": [{"type": "input_text", "text": resumed_msg.prompt}]}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
    store.event(&json!({
        "kind": "item",
        "threadId": tid,
        "item": {"id": "ext-reply", "threadId": tid, "kind": "assistant", "state": "complete", "text": "Done for teammate"}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "idle"}))?;

    // CRITICAL: artifact_shares::fence = 5 MUST be preserved after ExternalTeam settles,
    // human_attention at idle MUST stay false, and request_status preserves completed outcome!
    assert_eq!(
        user_version(&store)?,
        5,
        "settling ExternalTeam must return to artifact_shares fence 5, never clobber to 2"
    );
    assert_eq!(store.current_caller(&tid)?, Some(ext_caller.clone()));
    assert!(!store.human_recipient(&tid)?);
    assert!(!store.human_attention(&tid, Status::Idle)?);
    let status_info = store.request_status(&tid, &msg1.id)?;
    assert_eq!(status_info["state"], "completed");
    assert_eq!(status_info["outcome"], "replied");
    assert!(pre_team_open(root.path()).is_ok());

    // Remove the artifact share -> user_version returns cleanly to 2.
    store
        .conn
        .execute("DELETE FROM artifact_shares WHERE id='share-art-1'", [])?;
    store.sync_flag_schema_version()?;
    assert_eq!(user_version(&store)?, 2);

    // P1-1 regression proof: Outage (complete_outage) and Disconnected settlement drop
    // user_version 6 -> 2, yet subsequent enqueue_resume MUST preserve Caller::ExternalTeam
    // (NEVER fall back to Caller::User) and re-fence at v6! Stop (Status::Killed) also
    // drops user_version 6 -> 2 while keeping outcome="stopped" and ExternalTeam provenance.
    for (label, end_event, can_resume) in [
        (
            "outage",
            json!({
                "kind": "status",
                "threadId": tid,
                "status": "failed",
                "failedOn": {"kind": "gateway", "baseUrl": "https://example.test", "since": "2026-01-01T00:00:00Z", "attempts": 3}
            }),
            true,
        ),
        (
            "disconnected",
            json!({"kind": "status", "threadId": tid, "status": "disconnected"}),
            true,
        ),
        (
            "stop",
            json!({"kind": "status", "threadId": tid, "status": "killed"}),
            false,
        ),
    ] {
        let (msg, _) = store.enqueue_request(
            &tid,
            format!("Ask before {label}"),
            Vec::new(),
            Vec::new(),
            ext_caller.clone(),
            None,
        )?;
        assert_eq!(user_version(&store)?, 6);
        store.claim_queued(&tid, Some(&msg.id))?;
        store.event(&json!({
            "kind": "modelItem",
            "threadId": tid,
            "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
        }))?;
        store.event(
            &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
        )?;
        store.event(&end_event)?;
        assert_eq!(store.current_caller(&tid)?, Some(ext_caller.clone()));
        if can_resume {
            // While interrupted & resumable, `user_version` MUST STAY 6 so a
            // pre-Team (`2..=5`) binary cannot open and auto-resume the
            // rewritten row as `Caller::Thread { thread: "" }`!
            assert_eq!(
                user_version(&store)?,
                6,
                "{label} resumable interruption must stay fenced at user_version=6"
            );
            assert!(pre_team_open(root.path()).is_err());
            let (resumed, _) = store.enqueue_resume(&tid, Uuid::new_v4().to_string())?;
            let q = store.requests(&tid, RequestState::Queued)?;
            assert_eq!(q.len(), 1);
            assert_eq!(q[0].id, resumed.id);
            assert_eq!(
                q[0].caller, ext_caller,
                "resume after {label} must preserve Caller::ExternalTeam, never elevate to User"
            );
            assert_eq!(user_version(&store)?, 6);
            store.delete_queued(&tid, &resumed.id)?;
            // Thread is still disconnected -> remains fenced until canceled or completed.
            assert_eq!(user_version(&store)?, 6);
            store.cancel_external_team_requests_for_thread(&tid)?;
            assert_eq!(user_version(&store)?, 2);
            assert!(pre_team_open(root.path()).is_ok());
        } else {
            // Non-resumable settlement (`killed` / stopped) drops fence to 2 cleanly.
            assert_eq!(
                user_version(&store)?,
                2,
                "{label} non-resumable settlement must drop fence"
            );
            assert!(pre_team_open(root.path()).is_ok());
            assert_eq!(store.request_status(&tid, &msg.id)?["outcome"], "stopped");
        }
    }

    assert_eq!(user_version(&store)?, 2);
    // Cancel active external request while thread is STILL `running`:
    // fence MUST stay 6 while running so crash + rollback cannot resume it,
    // and drop to 2 once the turn finishes (`killed` / `idle`).
    let (msg_canceled, _) = store.enqueue_request(
        &tid,
        "Active before revoke".into(),
        Vec::new(),
        Vec::new(),
        Caller::ExternalTeam {
            peer_id: "peer-1".into(),
            share_id: "share-revoked".into(),
            request_id: "ext-canceled".into(),
            email: None,
            company_domain: None,
            verified_org: true,
        },
        None,
    )?;
    store.claim_queued(&tid, Some(&msg_canceled.id))?;
    store.event(&json!({
        "kind": "modelItem",
        "threadId": tid,
        "item": {"type": "message", "id": msg_canceled.id, "role": "user", "content": [{"type": "input_text", "text": msg_canceled.prompt}]}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
    assert_eq!(
        store.cancel_external_team_requests_for_share("share-revoked")?,
        1
    );
    // Still `running` -> stays fenced at 6 until the turn stops!
    assert_eq!(user_version(&store)?, 6);
    assert!(pre_team_open(root.path()).is_err());
    store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
    assert_eq!(user_version(&store)?, 6);
    let resume_err = store
        .enqueue_resume(&tid, Uuid::new_v4().to_string())
        .expect_err("canceled external request must refuse resume");
    assert!(
        resume_err.to_string().contains("canceled"),
        "{resume_err:#}"
    );
    store.event(&json!({"kind": "status", "threadId": tid, "status": "idle"}))?;
    assert_eq!(user_version(&store)?, 2);

    // Regression (P1): outage/disconnect -> revoke -> recovery MUST refuse resume!
    // Even after disconnect settlement rewrote `caller` to `thread` and moved
    // identity into `externalTeamCaller`, `revoke_share_and_cancel_requests`
    // MUST invalidate the settled row so `enqueue_resume` cannot restart it.
    let outage_share = {
        let mut db = TeamSharingDb::open(root.path(), &store.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: tid.clone(),
            host_ids: vec![store.host.clone()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: Vec::new(),
        })?
    };
    let (msg_outage, _) = store.enqueue_request(
        &tid,
        "Running before outage then revoke".into(),
        Vec::new(),
        Vec::new(),
        Caller::ExternalTeam {
            peer_id: "peer-1".into(),
            share_id: outage_share.id.clone(),
            request_id: "ext-outage-revoke".into(),
            email: None,
            company_domain: None,
            verified_org: true,
        },
        None,
    )?;
    store.claim_queued(&tid, Some(&msg_outage.id))?;
    store.event(&json!({
        "kind": "modelItem",
        "threadId": tid,
        "item": {"type": "message", "id": msg_outage.id, "role": "user", "content": [{"type": "input_text", "text": msg_outage.prompt}]}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
    // Outage/disconnect settles the row (rewriting caller -> thread + preserving externalTeamCaller)
    // AND keeps `user_version == 6` while resumable so pre-Team recovery cannot hijack it.
    store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
    assert_eq!(user_version(&store)?, 6);
    assert!(pre_team_open(root.path()).is_err());
    assert!(
        store.has_external_team_requests(&tid)?,
        "handoff must refuse a thread with an interrupted resumable external request"
    );
    // Now revoke the share while the thread sits disconnected!
    assert!(
        crate::team_sharing::revoke_share_and_cancel_requests(
            root.path(),
            &mut store,
            &outage_share.id,
        )?
        .is_some()
    );
    // Revocation marks outcome='canceled' AND sets stoppedByUser=true / clears failedOn,
    // making the thread non-resumable on BOTH current and pre-Team binaries and dropping fence to 2!
    assert_eq!(user_version(&store)?, 2);
    assert!(pre_team_open(root.path()).is_ok());
    let t_after_revoke = store.thread(&tid)?;
    assert_eq!(t_after_revoke.status, Status::Idle);
    assert!(t_after_revoke.stopped_by_user);
    assert!(t_after_revoke.failed_on.is_none());
    // Recovery attempts `enqueue_resume` -> MUST fail closed (refused even on pre-Team binaries because thread is Idle)!
    let outage_resume_err = store
        .enqueue_resume(&tid, Uuid::new_v4().to_string())
        .expect_err("revoked outage-settled external request must NOT resume on recovery");
    assert!(
        outage_resume_err.to_string().contains("not interrupted")
            || outage_resume_err.to_string().contains("canceled"),
        "{outage_resume_err:#}"
    );
    assert_eq!(user_version(&store)?, 2);

    // Interrupted external requests must be detected by `migrate::team_state`,
    // invalidated by `migrate::forget_team`, and stay non-resumable after a
    // full host move (`snapshot::write` -> `snapshot::restore`).
    let move_share = {
        let mut db = TeamSharingDb::open(root.path(), &store.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: tid.clone(),
            host_ids: vec![store.host.clone()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: Vec::new(),
        })?
    };
    let (msg_move_int, _) = store.enqueue_request(
        &tid,
        "Running before outage then host move".into(),
        Vec::new(),
        Vec::new(),
        Caller::ExternalTeam {
            peer_id: "peer-1".into(),
            share_id: move_share.id.clone(),
            request_id: "ext-move-interrupted".into(),
            email: None,
            company_domain: None,
            verified_org: true,
        },
        None,
    )?;
    store.claim_queued(&tid, Some(&msg_move_int.id))?;
    store.event(&json!({
        "kind": "modelItem",
        "threadId": tid,
        "item": {"type": "message", "id": msg_move_int.id, "role": "user", "content": [{"type": "input_text", "text": msg_move_int.prompt}]}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
    assert_eq!(user_version(&store)?, 6);
    assert!(
        crate::migrate::team_state(root.path())?
            .iter()
            .any(|s| s.contains("external team request")),
        "interrupted external request must block host move until forgotten"
    );
    let forgotten = crate::migrate::forget_team(root.path())?;
    assert!(
        forgotten
            .iter()
            .any(|s| s.contains("external team request")),
        "forget_team must invalidate interrupted external requests: {forgotten:?}"
    );
    assert_eq!(user_version(&store)?, 2);
    // Simulate moving the store to a new host via snapshot write + restore + reopen.
    let moved_root = tempfile::tempdir()?;
    let cfg_path = moved_root.path().join("config.toml");
    fs_err::write(&cfg_path, "")?;
    let snap_path = moved_root.path().join("move.tar.zst");
    let mut noop = |_: &str| {};
    snapshot::write(
        &store.conn,
        root.path(),
        &cfg_path,
        &store.host,
        "0.1.0-test",
        "/tmp",
        Vec::new(),
        "",
        &snap_path,
        &mut noop,
    )?;
    let restored_root = moved_root.path().join("restored");
    let restored_cfg = moved_root.path().join("restored-config.toml");
    fs_err::create_dir_all(&restored_root)?;
    snapshot::restore(&snap_path, &restored_root, &restored_cfg, true, "/tmp")?;
    let mut moved_store = Store::open(&restored_root)?;
    let moved_t = moved_store.thread(&tid)?;
    assert_eq!(moved_t.status, Status::Idle);
    assert!(moved_t.stopped_by_user);
    assert!(moved_t.failed_on.is_none());
    let moved_resume_err = moved_store
        .enqueue_resume(&tid, Uuid::new_v4().to_string())
        .expect_err("forgotten/revoked external work must NOT resume after a host move");
    assert!(
        moved_resume_err.to_string().contains("not interrupted")
            || moved_resume_err.to_string().contains("canceled"),
        "{moved_resume_err:#}"
    );

    // Same regression for `local_only` flag applied while disconnected:
    // clearing `local_only` afterward drops user_version back from 6 to 2.
    let (msg_flag_outage, _) = store.enqueue_request(
        &tid,
        "Running before outage then local_only".into(),
        Vec::new(),
        Vec::new(),
        Caller::ExternalTeam {
            peer_id: "peer-1".into(),
            share_id: "share-flag-outage".into(),
            request_id: "ext-flag-outage".into(),
            email: None,
            company_domain: None,
            verified_org: true,
        },
        None,
    )?;
    store.claim_queued(&tid, Some(&msg_flag_outage.id))?;
    store.event(&json!({
        "kind": "modelItem",
        "threadId": tid,
        "item": {"type": "message", "id": msg_flag_outage.id, "role": "user", "content": [{"type": "input_text", "text": msg_flag_outage.prompt}]}
    }))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
    store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
    assert!(store.cancel_external_team_requests_for_thread(&tid)? >= 1);
    store.set_flag(&tid, LOCAL_ONLY_FLAG, true)?;
    assert_eq!(user_version(&store)?, 6);
    assert!(
        store
            .enqueue_resume(&tid, Uuid::new_v4().to_string())
            .is_err(),
        "outage-settled request invalidated by local_only must NOT resume"
    );
    store.set_flag(&tid, LOCAL_ONLY_FLAG, false)?;
    assert_eq!(user_version(&store)?, 2);

    // Move blocking & forget_team detect and clear unsettled ExternalTeam rows in threads.sqlite.
    let (msg_move, _) = store.enqueue_request(
        &tid,
        "Ask before move".into(),
        Vec::new(),
        Vec::new(),
        ext_caller.clone(),
        None,
    )?;
    assert_eq!(user_version(&store)?, 6);
    assert!(
        crate::migrate::team_state(root.path())?
            .iter()
            .any(|s| s.contains("external team request"))
    );
    drop(store);
    let cleared = crate::migrate::forget_team(root.path())?;
    assert!(cleared.iter().any(|s| s.contains("external team request")));
    let mut store = Store::open(root.path())?;
    assert_eq!(user_version(&store)?, 2);
    let _ = msg_move;

    // revoke_share_and_cancel_requests revokes sidecar share AND cancels bound requests.
    let bound_share = {
        let mut db = TeamSharingDb::open(root.path(), &store.host)?;
        db.upsert_share(UpsertShareInput {
            id: None,
            target_kind: ShareTargetKind::Thread,
            target_id: tid.clone(),
            host_ids: vec![store.host.clone()],
            audience_kind: AudienceKind::Org,
            permission: SharePermission::Write,
            writes_paused: false,
            acl: Vec::new(),
        })?
    };
    let _ = store.enqueue_request(
        &tid,
        "Bound to share".into(),
        Vec::new(),
        Vec::new(),
        Caller::ExternalTeam {
            peer_id: "peer-1".into(),
            share_id: bound_share.id.clone(),
            request_id: "ext-bound".into(),
            email: None,
            company_domain: None,
            verified_org: true,
        },
        None,
    )?;
    assert_eq!(user_version(&store)?, 6);
    assert!(
        crate::team_sharing::revoke_share_and_cancel_requests(
            root.path(),
            &mut store,
            &bound_share.id
        )?
        .is_some()
    );
    assert_eq!(user_version(&store)?, 2);

    // Explicit settle helper & queued cancellation drop user_version from 6 -> 2.
    let (msg_a, _) = store.enqueue_request(
        &tid,
        "Queued A".into(),
        Vec::new(),
        Vec::new(),
        ext_caller.clone(),
        None,
    )?;
    let (msg_b, _) = store.enqueue_request(
        &tid,
        "Queued B".into(),
        Vec::new(),
        Vec::new(),
        ext_caller.clone(),
        None,
    )?;
    assert_eq!(user_version(&store)?, 6);
    assert!(store.settle_external_team_request(&tid, &msg_a.id)?);
    assert_eq!(
        user_version(&store)?,
        6,
        "second ExternalTeam row still active -> stays at v6"
    );
    store.delete_queued(&tid, &msg_b.id)?;
    assert_eq!(user_version(&store)?, 2);

    // Thread retirement clears queued ExternalTeam requests and drops user_version 6 -> 2.
    let _ = store.enqueue_request(
        &tid,
        "Queued before retire".into(),
        Vec::new(),
        Vec::new(),
        ext_caller.clone(),
        None,
    )?;
    assert_eq!(user_version(&store)?, 6);
    let mut t = store.thread(&tid)?;
    t.placement = Placement::Retired;
    store.save_thread(&t)?;
    store.settle_retired_requests(&tid)?;
    assert_eq!(user_version(&store)?, 2);

    // Restore thread and add a normal Caller::User request; pre-Team deserializer opens cleanly
    // and deserializes ALL rows (including settled ExternalTeam rows rewritten to Thread)!
    let mut t = store.thread(&tid)?;
    t.placement = Placement::Active;
    store.save_thread(&t)?;
    let _ = store.enqueue_request(
        &tid,
        "Normal user msg".into(),
        Vec::new(),
        Vec::new(),
        Caller::User,
        None,
    )?;
    drop(store);
    let parsed = pre_team_open(root.path())?;
    assert!(parsed.len() >= 2);
    assert!(
        parsed
            .iter()
            .any(|r| matches!(r.caller, PreTeamCaller::User))
    );

    // Verify the exact production fence SQL constants use partial indexes
    // (`threads_flagged` and `requests_external_team_resumable`) instead of full scans.
    {
        let conn = rusqlite::Connection::open(root.path().join("threads.sqlite"))?;
        let plan_flagged: Vec<String> = conn
            .prepare(&format!(
                "EXPLAIN QUERY PLAN {}",
                crate::team_sharing::LOCAL_ONLY_THREAD_FENCE_SQL
            ))?
            .query_map([LOCAL_ONLY_FLAG], |r| r.get::<_, String>(3))?
            .collect::<rusqlite::Result<_>>()?;
        assert!(
            plan_flagged.iter().any(|p| p.contains("threads_flagged")),
            "production LOCAL_ONLY_THREAD_FENCE_SQL must use threads_flagged partial index: {plan_flagged:?}"
        );
        let plan_resumable: Vec<String> = conn
            .prepare(&format!(
                "EXPLAIN QUERY PLAN {}",
                crate::team_sharing::RESUMABLE_EXTERNAL_TEAM_FENCE_SQL
            ))?
            .query_map([], |r| r.get::<_, String>(3))?
            .collect::<rusqlite::Result<_>>()?;
        assert!(
            plan_resumable
                .iter()
                .any(|p| p.contains("requests_external_team_resumable")),
            "production RESUMABLE_EXTERNAL_TEAM_FENCE_SQL must use requests_external_team_resumable partial index: {plan_resumable:?}"
        );
    }

    // Verify `validate_thread_flag` refuses setting `local_only` on already-published
    // agent threads or published conversations until unpublished.
    {
        let (pub_root, pub_core) = crate::session_tests::core()?;
        let pub_id = Uuid::new_v4().to_string();
        {
            let mut st = pub_core.state.store.lock();
            st.create(&pub_id, "Published", workspace(pub_root.path()))?;
            let mut t = st.thread(&pub_id)?;
            t.publication = Some(crate::model::Publication {
                name: "helper".into(),
                description: "pub".into(),
                audience: Vec::new(),
                instructions: String::new(),
            });
            st.save_thread(&t)?;
        }
        let pub_thread = pub_core.state.store.lock().thread(&pub_id)?;
        assert!(
            crate::modules::validate_thread_flag(
                &pub_core,
                Some(&pub_thread),
                LOCAL_ONLY_FLAG,
                true,
            )
            .is_err(),
            "enabling local_only on an already-published thread must be refused"
        );
        {
            let st = pub_core.state.store.lock();
            let mut t = st.thread(&pub_id)?;
            t.publication = None;
            t.published = Some(crate::model::Published {
                agent: "helper".into(),
                conversation: "c-1".into(),
                caller: crate::model::Caller {
                    login: "peer@example.test".into(),
                    host: "peer-h".into(),
                    host_name: "Peer".into(),
                },
            });
            st.save_thread(&t)?;
        }
        let conv_thread = pub_core.state.store.lock().thread(&pub_id)?;
        assert!(
            crate::modules::validate_thread_flag(
                &pub_core,
                Some(&conv_thread),
                LOCAL_ONLY_FLAG,
                true,
            )
            .is_err(),
            "enabling local_only on a published conversation must be refused"
        );
        {
            let st = pub_core.state.store.lock();
            let mut t = st.thread(&pub_id)?;
            t.published = None;
            st.save_thread(&t)?;
        }
        let clean_thread = pub_core.state.store.lock().thread(&pub_id)?;
        assert!(
            crate::modules::validate_thread_flag(
                &pub_core,
                Some(&clean_thread),
                LOCAL_ONLY_FLAG,
                true,
            )
            .is_ok(),
            "enabling local_only after unpublishing must succeed"
        );
        pub_core.state.agent.shutdown();
    }

    Ok(())
}

#[test]
fn preset_team_validation_capability_and_extension_directory_seam() -> Result<()> {
    // Built-in first-run sign-in preset defines [team] with an HTTPS /v1/team URL.
    let first = presets()
        .iter()
        .find(|p| p.first_run)
        .expect("built-in first-run preset exists");
    let team = first
        .team
        .as_ref()
        .expect("built-in sign-in preset configures [team]");
    assert!(team.base_url.starts_with("https://"), "{}", team.base_url);
    assert!(team.base_url.ends_with("/v1/team"), "{}", team.base_url);

    // Synthetic preset parsing: accepts valid HTTPS [team], rejects HTTP, rejects non-OAuth, rejects unknown fields.
    let valid_toml = r#"
id = "acme"
name = "Acme"
description = "Test sign-in preset"
connect = "sign-in"
signIn = "acme"

[oauth]
name = "Acme"
issuer = "https://auth.example.com"
clientId = "acme-cli"

[team]
baseUrl = "https://api.example.com/v1/team"

[[providers]]
id = "acme"
name = "Acme"
api = "responses"
baseUrl = "https://api.example.com/v1"
auth = "bearer"
credential = "session:acme"
"#;
    let parsed = parse_preset("acme", valid_toml)?;
    assert_eq!(parsed.connect, Connect::SignIn);
    assert_eq!(
        parsed.team,
        Some(PresetTeam {
            base_url: "https://api.example.com/v1/team".into()
        })
    );
    assert_eq!(
        PresetTeam {
            base_url: "https://api.example.com/v1/team/".into()
        }
        .normalized_base_url(),
        "https://api.example.com/v1/team"
    );

    let http_toml = valid_toml.replace(
        "https://api.example.com/v1/team",
        "http://api.example.com/v1/team",
    );
    assert!(parse_preset("acme", &http_toml).is_err());

    let extra_field_toml = valid_toml.replace(
        "baseUrl = \"https://api.example.com/v1/team\"",
        "baseUrl = \"https://api.example.com/v1/team\"\nextra = true",
    );
    assert!(parse_preset("acme", &extra_field_toml).is_err());

    let key_preset_with_team = r#"
id = "keyed"
name = "Keyed"
description = "API key preset"
connect = "key"

[team]
baseUrl = "https://api.example.com/v1/team"

[[providers]]
id = "keyed"
name = "Keyed"
api = "responses"
baseUrl = "https://api.example.com/v1"
auth = "bearer"
credential = "none"
"#;
    assert!(parse_preset("keyed", key_preset_with_team).is_err());

    // Single TEAM_SHARING capability: defined & withheld from shared daemons/clients now;
    // NOT advertised in DIAL_CAPABILITIES until PR 2b implements its wire handlers.
    assert!(!crate::peers::DIAL_CAPABILITIES.contains(&link::TEAM_SHARING));
    assert!(link::PEER_ONLY_CAPABILITIES.contains(&link::TEAM_SHARING));

    let make_hello = |shared: bool| Hello {
        role: Role::Control,
        client: ClientId("c1".into()),
        protocol: PROTOCOL,
        host: "h1".into(),
        name: "box".into(),
        version: "0.1.0".into(),
        instance: "inst".into(),
        capabilities: vec![link::TEAM_SHARING.into(), link::PULL.into()],
        link_level: LINK_LEVEL,
        shared,
        os: None,
        home: None,
    };
    assert!(
        filter_hello_capabilities(make_hello(false), false)
            .capabilities
            .contains(&link::TEAM_SHARING.to_owned())
    );
    assert!(
        !filter_hello_capabilities(make_hello(false), true)
            .capabilities
            .contains(&link::TEAM_SHARING.to_owned())
    );
    assert!(
        !filter_hello_capabilities(make_hello(true), false)
            .capabilities
            .contains(&link::TEAM_SHARING.to_owned())
    );

    let team_event = format!(r#"{{"event":"{EVENT}","payload":{{}}}}"#);
    assert!(allow_share_event(false, &team_event));
    assert!(!allow_share_event(true, &team_event));

    // ExtensionModule::team_directories() seam registers and deduplicates custom directories.
    struct StubDir(&'static str);
    impl TeamDirectory for StubDir {
        fn id(&self) -> &'static str {
            self.0
        }
        fn is_available(&self, _core: &Core) -> bool {
            true
        }
        fn list_peers<'a>(&'a self, _core: &'a Core) -> BoxFuture<'a, Result<Vec<DirectoryPeer>>> {
            Box::pin(async { Ok(Vec::new()) })
        }
        fn list_shares<'a>(
            &'a self,
            _core: &'a Core,
        ) -> BoxFuture<'a, Result<Vec<DirectoryShare>>> {
            Box::pin(async { Ok(Vec::new()) })
        }
    }
    struct StubDirModule;
    impl ExtensionModule for StubDirModule {
        fn id(&self) -> &'static str {
            "test-team-dir-module"
        }
        fn team_directories(&self) -> Vec<Arc<dyn TeamDirectory>> {
            vec![Arc::new(StubDir("stub-dir")), Arc::new(StubDir("stub-dir"))]
        }
    }
    static ONCE: OnceLock<()> = OnceLock::new();
    ONCE.get_or_init(|| {
        register(Arc::new(StubDirModule)).expect("register stub team directory module");
    });
    let dirs = directories();
    assert_eq!(dirs.iter().filter(|d| d.id() == "stub-dir").count(), 1);
    Ok(())
}

/// Structural revert-fail test proving the single execution choke point
/// (`authorize_external_team_request` / `action::send` / `authorize_external_team_thread_resume`)
/// refuses revoked/paused/disabled external work across:
/// 1. Host move (`snapshot::write` -> `snapshot::restore`, where sidecar shares do not transfer)
/// 2. Stop All Threads (`interrupted_by_all = true`) + Resume
/// 3. Retire + Restore
/// 4. `Sending` delivery race (`claim_queued` -> revoke -> `action::send` + late `modelItem`)
/// 5. Unrelated user outage recovery preserved when a queued external request is revoked
#[tokio::test(flavor = "multi_thread")]
async fn choke_point_refuses_revoked_external_work_across_move_stop_all_retire_and_races()
-> Result<()> {
    use crate::action::{DeliveryOutcome, send as action_send};
    use crate::team_sharing::{
        authorize_external_team_request, authorize_external_team_thread_resume,
    };

    // --- Path 1: Host move (sidecar team-sharing.sqlite does not transfer) ---
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "Move Choke Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let msg = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &tid,
                "External ask before move".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-move-choke".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            // Control: while share is active on original host, choke point admits it.
            assert!(authorize_external_team_request(
                root.path(),
                &TeamSharingConfig::default(),
                &mut store,
                &tid,
                &msg.id,
            )?);
            msg
        };
        // Snapshot & restore to a fresh destination root (team-sharing.sqlite is excluded).
        let moved_dir = tempfile::tempdir()?;
        let cfg_path = moved_dir.path().join("config.toml");
        fs_err::write(&cfg_path, "")?;
        let snap_path = moved_dir.path().join("move-choke.tar.zst");
        {
            let store = core.state.store.lock();
            let mut noop = |_: &str| {};
            snapshot::write(
                &store.conn,
                root.path(),
                &cfg_path,
                &store.host,
                "0.1.0-test",
                "/tmp",
                Vec::new(),
                "",
                &snap_path,
                &mut noop,
            )?;
        }
        let restored_root = moved_dir.path().join("restored");
        let restored_cfg = moved_dir.path().join("restored-config.toml");
        fs_err::create_dir_all(&restored_root)?;
        snapshot::restore(&snap_path, &restored_root, &restored_cfg, true, "/tmp")?;
        let mut moved_store = Store::open(&restored_root)?;
        // Even if `forget_team` were bypassed, the single choke point refuses the
        // moved external request because no active share exists on the destination host.
        assert!(!authorize_external_team_request(
            &restored_root,
            &TeamSharingConfig::default(),
            &mut moved_store,
            &tid,
            &msg.id,
        )?);
        assert_eq!(
            moved_store.request_status(&tid, &msg.id)?["outcome"],
            "canceled"
        );
        assert_eq!(user_version(&moved_store)?, 2);
        core.state.agent.shutdown();
    }

    // --- Path 2: Stop All Threads (`interrupted_by_all = true`) + Resume ---
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "StopAll Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let msg = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &tid,
                "External ask hit by Stop All".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-stop-all".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid, Some(&msg.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
            )?;
            // Simulate `take_for_stop_all`: marks `interrupted_by_all` & `stopped_by_all` & `queue_paused`,
            // then ends turn as `idle` (which settles as `Killed` / outcome `stopped`).
            let mut t = store.thread(&tid)?;
            t.interrupted_by_all = true;
            t.stopped_by_all = true;
            t.queue_paused = true;
            store.save_thread(&t)?;
            store.event(&json!({"kind": "status", "threadId": tid, "status": "idle"}))?;
            // While interrupted_by_all is live and un-revoked, rollback fence MUST stay 6!
            assert_eq!(user_version(&store)?, 6);
            assert!(store.has_external_team_requests(&tid)?);
            assert!(
                crate::migrate::team_state(root.path())?
                    .iter()
                    .any(|s| s.contains("external team request"))
            );
            msg
        };
        // Revoke the share directly in sidecar DB (without calling cancel helper first)
        // to prove the structural choke point alone refuses Stop-All resume!
        {
            let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
            db.revoke_share(&share.id)?;
        }
        {
            let mut store = core.state.store.lock();
            assert!(!authorize_external_team_thread_resume(
                root.path(),
                &TeamSharingConfig::default(),
                &mut store,
                &tid,
            )?);
            let t = store.thread(&tid)?;
            assert!(!t.interrupted_by_all);
            assert!(!t.stopped_by_all);
            assert_eq!(t.status, Status::Idle);
            assert_eq!(store.request_status(&tid, &msg.id)?["outcome"], "canceled");
            assert_eq!(user_version(&store)?, 2);
        }
        core.state.agent.shutdown();
    }

    // --- Path 3: Retire + Restore ---
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "RetireRestore Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let msg = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &tid,
                "External ask retired then restored".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-retire-restore".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid, Some(&msg.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
            )?;
            store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
            // Retire the interrupted thread: fence MUST stay 6 (no retire->restore downgrade hole!).
            let mut t = store.thread(&tid)?;
            t.placement = Placement::Retired;
            store.save_thread(&t)?;
            assert_eq!(user_version(&store)?, 6);
            // Restore the thread.
            let mut t = store.thread(&tid)?;
            t.placement = Placement::Active;
            store.save_thread(&t)?;
            assert_eq!(user_version(&store)?, 6);
            msg
        };
        // Pause writes on the share -> choke point refuses resume and settles canceled.
        {
            let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
            db.set_writes_paused(&share.id, true)?;
        }
        {
            let mut store = core.state.store.lock();
            assert!(!authorize_external_team_thread_resume(
                root.path(),
                &TeamSharingConfig::default(),
                &mut store,
                &tid,
            )?);
            assert_eq!(store.request_status(&tid, &msg.id)?["outcome"], "canceled");
            assert_eq!(user_version(&store)?, 2);
        }
        core.state.agent.shutdown();
    }

    // --- Path 4: `Sending` delivery race (`action::send`) + late `modelItem` ---
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "Sending Race Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let claimed = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &tid,
                "External ask mid-delivery".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-sending-race".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            // Delivery claims the message (`QueueState::Sending`) BEFORE revocation arrives.
            store.claim_queued(&tid, Some(&msg.id))?.unwrap()
        };
        // Revoke share while delivery holds the `Sending` message.
        {
            let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
            db.revoke_share(&share.id)?;
        }
        let epochs = core.state.agent.epochs(&tid);
        let outcome = action_send(&core, &claimed, epochs.kills, epochs.stops).await?;
        assert!(
            matches!(outcome, DeliveryOutcome::Refused),
            "action::send choke point must refuse a Sending external message once revoked"
        );
        assert!(
            !core.state.store.lock().thread(&tid)?.queue_paused,
            "refusing a revoked external message must NOT pause the thread's queue"
        );
        assert_eq!(
            core.state.agent.admissions(&tid),
            0,
            "refused external message must never admit a turn"
        );
        {
            let mut store = core.state.store.lock();
            assert_eq!(
                store.request_status(&tid, &claimed.id)?["outcome"],
                "canceled"
            );
            // Late `modelItem` event must NOT reactivate the canceled request row!
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": claimed.id, "role": "user", "content": [{"type": "input_text", "text": claimed.prompt}]}
            }))?;
            assert!(store.requests(&tid, RequestState::Active)?.is_empty());
            assert_eq!(
                store.request_status(&tid, &claimed.id)?["outcome"],
                "canceled"
            );
        }
        core.state.agent.shutdown();
    }

    // --- Path 5: Unrelated user outage recovery preserved when queued external request is revoked ---
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "User Outage Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let (user_msg, ext_msg) = {
            let mut store = core.state.store.lock();
            let (u, _) = store.enqueue_request(
                &tid,
                "User turn hit by outage".into(),
                Vec::new(),
                Vec::new(),
                Caller::User,
                None,
            )?;
            store.claim_queued(&tid, Some(&u.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": u.id, "role": "user", "content": [{"type": "input_text", "text": u.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
            )?;
            store.event(&json!({
                "kind": "status",
                "threadId": tid,
                "status": "failed",
                "failedOn": {"kind": "gateway", "baseUrl": "https://example.test", "since": "2026-01-01T00:00:00Z", "attempts": 2}
            }))?;
            // Queue an external request behind the user's failed turn.
            let (e, _) = store.enqueue_request(
                &tid,
                "Queued external behind user outage".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-behind-user".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            (u, e)
        };
        {
            let mut store = core.state.store.lock();
            assert!(
                crate::team_sharing::revoke_share_and_cancel_requests(
                    root.path(),
                    &mut store,
                    &share.id,
                )?
                .is_some()
            );
            // External request is canceled, while user's failed outage state is 100% preserved!
            assert_eq!(
                store.request_status(&tid, &ext_msg.id)?["outcome"],
                "canceled"
            );
            let t = store.thread(&tid)?;
            assert_eq!(t.request_id.as_deref(), Some(user_msg.id.as_str()));
            assert_eq!(t.status, Status::Failed);
            assert!(t.failed_on.is_some());
            assert!(!t.stopped_by_user);
            // User's recovery resume succeeds cleanly as Caller::User!
            let (resumed, _) = store.enqueue_resume(&tid, Uuid::new_v4().to_string())?;
            let q = store.requests(&tid, RequestState::Queued)?;
            assert_eq!(q.len(), 1);
            assert_eq!(q[0].id, resumed.id);
            assert_eq!(q[0].caller, Caller::User);
        }
        core.state.agent.shutdown();
    }

    Ok(())
}

/// Property-style permutation test: across every combination of lifecycle
/// transitions, revocation triggers, and ordering, NO external-team work is
/// ever admitted by the choke point once any revocation condition holds.
#[tokio::test(flavor = "multi_thread")]
async fn property_no_external_work_runs_after_revocation_under_any_op_order() -> Result<()> {
    use crate::action::{DeliveryOutcome, send as action_send};
    use crate::team_sharing::{
        authorize_external_team_request, authorize_external_team_thread_resume,
    };

    #[derive(Clone, Copy, Debug)]
    enum Lifecycle {
        QueuedOnly,
        ClaimedSending,
        Disconnected,
        OutageFailed,
        StoppedByAll,
        DisconnectedRetireRestore,
        StoppedByAllRetireRestore,
    }

    #[derive(Clone, Copy, Debug)]
    enum Revocation {
        RevokeShare,
        PauseWrites,
        DowngradeRead,
        RemovePeerAcl,
        TurnSharingOff,
        FlagLocalOnly,
        LeaveSharedWarp,
        HostMoveWithoutSidecar,
    }

    let lifecycles = [
        Lifecycle::QueuedOnly,
        Lifecycle::ClaimedSending,
        Lifecycle::Disconnected,
        Lifecycle::OutageFailed,
        Lifecycle::StoppedByAll,
        Lifecycle::DisconnectedRetireRestore,
        Lifecycle::StoppedByAllRetireRestore,
    ];
    let revocations = [
        Revocation::RevokeShare,
        Revocation::PauseWrites,
        Revocation::DowngradeRead,
        Revocation::RemovePeerAcl,
        Revocation::TurnSharingOff,
        Revocation::FlagLocalOnly,
        Revocation::LeaveSharedWarp,
        Revocation::HostMoveWithoutSidecar,
    ];

    let mut cases_checked = 0usize;
    for &lifecycle in &lifecycles {
        for &revocation in &revocations {
            for revoke_before_transition in [false, true] {
                if revoke_before_transition
                    && matches!(
                        revocation,
                        Revocation::FlagLocalOnly | Revocation::HostMoveWithoutSidecar
                    )
                {
                    continue;
                }
                let (root, core) = crate::session_tests::core()?;
                let tid = Uuid::new_v4().to_string();
                let warp_id = {
                    let mut store = core.state.store.lock();
                    store.create(&tid, "Prop Thread", workspace(root.path()))?;
                    let w = store.create_warp("Prop Warp")?;
                    store.assign_warp(&tid, Some(&w.id))?;
                    w.id
                };
                let target_kind = if matches!(revocation, Revocation::LeaveSharedWarp) {
                    ShareTargetKind::Warp
                } else {
                    ShareTargetKind::Thread
                };
                let target_id = if matches!(revocation, Revocation::LeaveSharedWarp) {
                    warp_id.clone()
                } else {
                    tid.clone()
                };
                let share = {
                    let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
                    db.upsert_share(UpsertShareInput {
                        id: None,
                        target_kind,
                        target_id,
                        host_ids: vec![core.state.host.clone()],
                        audience_kind: AudienceKind::Peers,
                        permission: SharePermission::Write,
                        writes_paused: false,
                        acl: vec![AclRecipient {
                            kind: RecipientKind::Peer,
                            id: "peer-allowed".into(),
                        }],
                    })?
                };
                let msg = {
                    let mut store = core.state.store.lock();
                    let (msg, _) = store.enqueue_request(
                        &tid,
                        "Property external ask".into(),
                        Vec::new(),
                        Vec::new(),
                        Caller::ExternalTeam {
                            peer_id: "peer-allowed".into(),
                            share_id: share.id.clone(),
                            request_id: format!("prop-{cases_checked}"),
                            email: None,
                            company_domain: None,
                            verified_org: false,
                        },
                        None,
                    )?;
                    // Control: authorized before revocation.
                    assert!(
                        authorize_external_team_request(
                            root.path(),
                            &TeamSharingConfig::default(),
                            &mut store,
                            &tid,
                            &msg.id,
                        )?,
                        "control must authorize before revocation ({lifecycle:?}, {revocation:?})"
                    );
                    msg
                };

                let apply_revocation = |core: &Core,
                                        root: &std::path::Path,
                                        tid: &str,
                                        share_id: &str|
                 -> Result<()> {
                    match revocation {
                        Revocation::RevokeShare => {
                            let mut db = TeamSharingDb::open(root, &core.state.host)?;
                            db.revoke_share(share_id)?;
                        }
                        Revocation::PauseWrites => {
                            let mut db = TeamSharingDb::open(root, &core.state.host)?;
                            db.set_writes_paused(share_id, true)?;
                        }
                        Revocation::DowngradeRead => {
                            let mut db = TeamSharingDb::open(root, &core.state.host)?;
                            let s = db.get_share(share_id)?.unwrap();
                            db.upsert_share(UpsertShareInput {
                                id: Some(s.id),
                                target_kind: s.target_kind,
                                target_id: s.target_id,
                                host_ids: s.host_ids,
                                audience_kind: s.audience_kind,
                                permission: SharePermission::Read,
                                writes_paused: false,
                                acl: s.acl,
                            })?;
                        }
                        Revocation::RemovePeerAcl => {
                            let mut db = TeamSharingDb::open(root, &core.state.host)?;
                            let s = db.get_share(share_id)?.unwrap();
                            db.upsert_share(UpsertShareInput {
                                id: Some(s.id),
                                target_kind: s.target_kind,
                                target_id: s.target_id,
                                host_ids: s.host_ids,
                                audience_kind: s.audience_kind,
                                permission: s.permission,
                                writes_paused: false,
                                acl: vec![AclRecipient {
                                    kind: RecipientKind::Peer,
                                    id: "peer-other".into(),
                                }],
                            })?;
                        }
                        Revocation::TurnSharingOff => {
                            core.state.config.lock().team_sharing.iroh_enabled = Some(false);
                        }
                        Revocation::FlagLocalOnly => {
                            core.state
                                .store
                                .lock()
                                .set_flag(tid, LOCAL_ONLY_FLAG, true)?;
                        }
                        Revocation::LeaveSharedWarp => {
                            core.state.store.lock().assign_warp(tid, None)?;
                        }
                        Revocation::HostMoveWithoutSidecar => {
                            crate::team_sharing::db::remove_sidecars(root)?;
                        }
                    }
                    Ok(())
                };

                if revoke_before_transition {
                    apply_revocation(&core, root.path(), &tid, &share.id)?;
                }

                // Apply lifecycle transition.
                {
                    let mut store = core.state.store.lock();
                    match lifecycle {
                        Lifecycle::QueuedOnly => {}
                        Lifecycle::ClaimedSending => {
                            let _ = store.claim_queued(&tid, Some(&msg.id))?;
                        }
                        Lifecycle::Disconnected
                        | Lifecycle::OutageFailed
                        | Lifecycle::StoppedByAll
                        | Lifecycle::DisconnectedRetireRestore
                        | Lifecycle::StoppedByAllRetireRestore => {
                            let _ = store.claim_queued(&tid, Some(&msg.id))?;
                            store.event(&json!({
                                "kind": "modelItem",
                                "threadId": tid,
                                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
                            }))?;
                            store.event(&json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}))?;
                            match lifecycle {
                                Lifecycle::Disconnected | Lifecycle::DisconnectedRetireRestore => {
                                    store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
                                }
                                Lifecycle::OutageFailed => {
                                    store.event(&json!({
                                        "kind": "status",
                                        "threadId": tid,
                                        "status": "failed",
                                        "failedOn": {"kind": "gateway", "baseUrl": "https://example.test", "since": "2026-01-01T00:00:00Z", "attempts": 1}
                                    }))?;
                                }
                                Lifecycle::StoppedByAll | Lifecycle::StoppedByAllRetireRestore => {
                                    let mut t = store.thread(&tid)?;
                                    t.interrupted_by_all = true;
                                    t.stopped_by_all = true;
                                    t.queue_paused = true;
                                    store.save_thread(&t)?;
                                    store.event(&json!({"kind": "status", "threadId": tid, "status": "idle"}))?;
                                }
                                _ => unreachable!(),
                            }
                            if matches!(
                                lifecycle,
                                Lifecycle::DisconnectedRetireRestore
                                    | Lifecycle::StoppedByAllRetireRestore
                            ) {
                                let mut t = store.thread(&tid)?;
                                t.placement = Placement::Retired;
                                store.save_thread(&t)?;
                                t.placement = Placement::Active;
                                store.save_thread(&t)?;
                            }
                        }
                    }
                }

                if !revoke_before_transition {
                    apply_revocation(&core, root.path(), &tid, &share.id)?;
                }

                // Universal invariant driven through REAL production paths:
                // queued/Sending go through `action::send`; interrupted states
                // go through `queue::submit_as(RequestOrigin::Resume)` and
                // `Action::ResumeAll` (not replaying already-delivered messages).
                let epochs = core.state.agent.epochs(&tid);
                match lifecycle {
                    Lifecycle::QueuedOnly | Lifecycle::ClaimedSending => {
                        let send_outcome =
                            action_send(&core, &msg, epochs.kills, epochs.stops).await?;
                        assert!(
                            matches!(send_outcome, DeliveryOutcome::Refused),
                            "action::send MUST refuse revoked external work ({lifecycle:?}, {revocation:?}, before={revoke_before_transition})"
                        );
                    }
                    Lifecycle::StoppedByAll | Lifecycle::StoppedByAllRetireRestore => {
                        let _ =
                            crate::action::dispatch(&core, Actor::User, Action::ResumeAll).await?;
                        assert!(
                            crate::queue::submit_as(
                                &core,
                                &tid,
                                String::new(),
                                Vec::new(),
                                Vec::new(),
                                crate::queue::Delivery::Queue,
                                crate::queue::RequestOrigin::Resume {
                                    request: Uuid::new_v4().to_string(),
                                },
                                true,
                                epochs,
                            )
                            .is_err(),
                            "submit_as(Resume) MUST refuse revoked StopAll work ({lifecycle:?}, {revocation:?}, before={revoke_before_transition})"
                        );
                    }
                    Lifecycle::Disconnected
                    | Lifecycle::OutageFailed
                    | Lifecycle::DisconnectedRetireRestore => {
                        assert!(
                            crate::queue::submit_as(
                                &core,
                                &tid,
                                String::new(),
                                Vec::new(),
                                Vec::new(),
                                crate::queue::Delivery::Queue,
                                crate::queue::RequestOrigin::Resume {
                                    request: Uuid::new_v4().to_string(),
                                },
                                true,
                                epochs,
                            )
                            .is_err(),
                            "submit_as(Resume) MUST refuse revoked interrupted work ({lifecycle:?}, {revocation:?}, before={revoke_before_transition})"
                        );
                    }
                }
                assert_eq!(core.state.agent.admissions(&tid), 0);
                {
                    let cfg = core.state.config.lock().team_sharing;
                    let mut store = core.state.store.lock();
                    assert!(!authorize_external_team_request(
                        root.path(),
                        &cfg,
                        &mut store,
                        &tid,
                        &msg.id,
                    )?);
                    if store.thread(&tid)?.request_id.as_deref() == Some(msg.id.as_str()) {
                        assert!(!authorize_external_team_thread_resume(
                            root.path(),
                            &cfg,
                            &mut store,
                            &tid,
                        )?);
                    }
                    assert_eq!(store.request_status(&tid, &msg.id)?["outcome"], "canceled");
                }
                core.state.agent.shutdown();
                cases_checked += 1;
            }
        }
    }
    assert!(
        cases_checked >= 90,
        "expected >= 90 permutations, ran {cases_checked}"
    );
    Ok(())
}

/// Exhaustive end-to-end test covering EVERY turn-admission, startup-recovery,
/// tool-start, rollback-fence, `forget_team`, and `local_only` reader entry
/// point — plus a source-level structural guard asserting `Agent::admit_turn`
/// is the sole call site of `count_admission`.
#[tokio::test(flavor = "multi_thread")]
async fn exhaustive_all_turn_and_tool_admission_entry_points_enforce_choke_point() -> Result<()> {
    // 1. Peer wake (`Agent::wake_peer` -> `start_admitted` -> `admit_turn`) on
    //    a Delegating thread with an active external request after DB-only revoke:
    //    must refuse with `admissions == 0` and settle `'canceled'`.
    {
        let (root, core) = crate::session_tests::core()?;
        let parent = Uuid::new_v4().to_string();
        let child = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&parent, "Delegating Parent", workspace(root.path()))?;
            store.create(&child, "Worker Child", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: parent.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let msg = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &parent,
                "External delegating task".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-peer-wake".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&parent, Some(&msg.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": parent,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(&json!({"kind": "status", "threadId": parent, "status": "delegating"}))?;
            let _ = store.post_peer(
                &parent,
                &child,
                None,
                crate::delegation::PeerKind::Message,
                "Child finished",
            )?;
            msg
        };
        // DB-only revocation (no cancel helper called!).
        {
            let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
            db.revoke_share(&share.id)?;
        }
        core.state.agent.wake_peer(&core, &parent)?;
        tokio::task::yield_now().await;
        assert_eq!(
            core.state.agent.admissions(&parent),
            0,
            "peer wake on revoked external turn must admit 0 turns"
        );
        {
            let store = core.state.store.lock();
            assert_eq!(
                store.request_status(&parent, &msg.id)?["outcome"],
                "canceled"
            );
        }
        core.state.agent.shutdown();
    }

    // 2. Persistent-thread restart (`sleep::resume_persistent` -> `queue::submit`
    //    -> `action::send` -> `admit_turn`) carrying an active external request
    //    whose share was revoked while the daemon was down: must admit 0 turns.
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "Persistent External", workspace(root.path()))?;
            let mut t = store.thread(&tid)?;
            t.persistent = Some(crate::model::Persistence {
                tick_secs: 3600,
                failures: 0,
                quiet_ticks: 0,
                tick_backoff_max_minutes: None,
                retry_after: None,
                last_failure: None,
            });
            store.save_thread(&t)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let msg = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &tid,
                "External work on persistent thread".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-persist-restart".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid, Some(&msg.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
            )?;
            // Simulate daemon startup noticing the interrupted persistent thread
            // while keeping its active external request open (`Store::open`).
            let mut t = store.thread(&tid)?;
            t.status = Status::Disconnected;
            store.save_thread(&t)?;
            store.restart = Some(crate::sleep::Restart {
                at: "2026-12-16T00:00:00Z".into(),
                down_secs: Some(30),
                interrupted: vec![crate::sleep::Interrupted {
                    id: tid.clone(),
                    title: t.title.clone(),
                    requests: 1,
                    resumed: true,
                }],
            });
            msg
        };
        // Share revoked while daemon was down!
        {
            let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
            db.revoke_share(&share.id)?;
        }
        crate::sleep::resume_persistent(&core)?;
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        loop {
            let outcome = core.state.store.lock().request_status(&tid, &msg.id)?["outcome"]
                .as_str()
                .map(str::to_owned);
            if outcome.as_deref() == Some("canceled") {
                break;
            }
            assert!(
                tokio::time::Instant::now() < deadline,
                "persistent restart notice did not cancel revoked carried external request"
            );
            tokio::time::sleep(std::time::Duration::from_millis(15)).await;
        }
        assert_eq!(
            core.state.agent.admissions(&tid),
            0,
            "persistent restart carrying a revoked external request must admit 0 turns"
        );

        // 2b. Persistent-thread restart where the share is VALID at restart
        //     admission and revoked AFTER the restart turn begins: restart
        //     notice MUST inherit `Caller::ExternalTeam`, so mid-turn
        //     revocation blocks tools, keeps read/delegation scope locked, and
        //     disconnecting the restart turn keeps `user_version == 6`!
        let tid_post = Uuid::new_v4().to_string();
        let share_post = {
            let mut store = core.state.store.lock();
            store.create(
                &tid_post,
                "Persistent Post-Restart Revoke",
                workspace(root.path()),
            )?;
            let mut t = store.thread(&tid_post)?;
            t.persistent = Some(crate::model::Persistence {
                tick_secs: 3600,
                failures: 0,
                quiet_ticks: 0,
                tick_backoff_max_minutes: None,
                retry_after: None,
                last_failure: None,
            });
            store.save_thread(&t)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_post.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (orig, _) = store.enqueue_request(
                &tid_post,
                "Active external before restart".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_post.id.clone(),
                    request_id: "ext-post-restart".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_post, Some(&orig.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_post,
                "item": {"type": "message", "id": orig.id, "role": "user", "content": [{"type": "input_text", "text": orig.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_post, "status": "running", "turn": true}),
            )?;
            let mut t = store.thread(&tid_post)?;
            t.status = Status::Disconnected;
            t.queue_paused = true;
            store.save_thread(&t)?;
            let epochs = core.state.agent.epochs(&tid_post);
            drop(store);
            let (restart_id, _) = crate::queue::submit(
                &core,
                &tid_post,
                "Restart notice".into(),
                Vec::new(),
                Vec::new(),
                crate::queue::Delivery::Queue,
                crate::queue::RequestOrigin::Scheduled {
                    notice: crate::message::Notice::Restart {
                        text: "Restart notice".into(),
                    },
                    request: None,
                },
                epochs,
            )?;
            let mut store = core.state.store.lock();
            let meta = store
                .external_team_caller_for_request(&tid_post, &restart_id)?
                .expect("persistent restart notice must inherit Caller::ExternalTeam");
            assert_eq!(meta.caller.share_id, share_post.id);
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_post,
                "item": {"type": "message", "id": restart_id, "role": "user", "content": [{"type": "input_text", "text": "Restart notice"}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_post, "status": "running", "turn": true}),
            )?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.revoke_share(&share_post.id)?;
        }
        assert!(
            crate::agent::external_team_tool_gate(&core, &tid_post, "read_thread")
                .is_some_and(|r| r.contains("revoked"))
        );
        assert!(
            crate::agent::external_team_tool_gate(&core, &tid_post, "read_brief")
                .is_some_and(|r| r.contains("revoked"))
        );
        assert!(
            core.state
                .store
                .lock()
                .is_running_external_team_turn(&tid_post)?
        );
        {
            let mut store = core.state.store.lock();
            store.event(
                &json!({"kind": "status", "threadId": tid_post, "status": "disconnected"}),
            )?;
            assert_eq!(user_version(&store)?, 6);
            // Scheduled timer recovery (`enqueue_scheduled` on settled failed/disconnected
            // external thread) MUST STILL inherit `Caller::ExternalTeam` (NOT Caller::User)!
            let timer_msg = store.enqueue_reminder(
                &tid_post,
                crate::message::Notice::Interrupted {
                    since: "2026-12-16T00:00:00Z".into(),
                },
            )?;
            let timer_meta = store
                .external_team_caller_for_request(&tid_post, &timer_msg.id)?
                .expect("scheduled recovery on interrupted external thread must inherit Caller::ExternalTeam");
            assert_eq!(timer_meta.caller.share_id, share_post.id);
            assert!(!crate::team_sharing::authorize_external_team_request(
                root.path(),
                &TeamSharingConfig::default(),
                &mut store,
                &tid_post,
                &timer_msg.id,
            )?);
        }

        // 2c. External restart notice prompt MUST filter out `private`,
        //     `local_only`, AND unrelated unshared ordinary thread titles & IDs!
        let tid_ext_r = Uuid::new_v4().to_string();
        let tid_priv_r = Uuid::new_v4().to_string();
        let tid_local_r = Uuid::new_v4().to_string();
        let tid_unshared_r = Uuid::new_v4().to_string();
        let share_r = {
            let mut store = core.state.store.lock();
            store.create(&tid_ext_r, "External Persistent", workspace(root.path()))?;
            store.create(
                &tid_priv_r,
                "TOP_SECRET_PRIVATE_TITLE",
                workspace(root.path()),
            )?;
            store.create(
                &tid_local_r,
                "TOP_SECRET_LOCAL_TITLE",
                workspace(root.path()),
            )?;
            store.create(
                &tid_unshared_r,
                "UNSHARED_ORDINARY_TITLE",
                workspace(root.path()),
            )?;
            store.set_flag(&tid_priv_r, "private", true)?;
            store.set_flag(&tid_local_r, LOCAL_ONLY_FLAG, true)?;
            for t_id in [&tid_ext_r, &tid_priv_r, &tid_local_r, &tid_unshared_r] {
                let mut t = store.thread(t_id)?;
                t.persistent = Some(crate::model::Persistence {
                    tick_secs: 3600,
                    failures: 0,
                    quiet_ticks: 0,
                    tick_backoff_max_minutes: None,
                    retry_after: None,
                    last_failure: None,
                });
                store.save_thread(&t)?;
            }
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_ext_r.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (orig, _) = store.enqueue_request(
                &tid_ext_r,
                "External persistent work".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_r.id.clone(),
                    request_id: "ext-filter-notice".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            // Durable provenance: external queued messages carry `from = Some("external:peer-1")`
            // so `memory::speaker` NEVER attributes them to the owner (`Speaker::User`).
            assert_eq!(orig.from.as_deref(), Some("external:peer-1"));
            let rendered_item = crate::action::user_item(&orig, "2026-12-16T00:00:00Z".into());
            assert!(
                crate::memory::speaker(&rendered_item).is_none(),
                "external-team message must never be classified as owner-authored memory evidence"
            );
            store.claim_queued(&tid_ext_r, Some(&orig.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_ext_r,
                "item": {"type": "message", "id": orig.id, "role": "user", "content": [{"type": "input_text", "text": orig.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_ext_r, "status": "running", "turn": true}),
            )?;
            let (seed, _) = store.enqueue_request_with(
                &tid_ext_r,
                "placeholder".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_r.id.clone(),
                    request_id: "ext-filter-notice".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
                crate::queue::EnqueueFields {
                    scheduled: true,
                    message: Some(crate::message::Message::Notice {
                        notice: crate::message::Notice::Restart {
                            text: "placeholder".into(),
                        },
                    }),
                    ..Default::default()
                },
            )?;
            assert!(!seed.id.is_empty());
            store.restart = Some(crate::sleep::Restart {
                at: "2026-12-16T00:00:00Z".into(),
                down_secs: Some(30),
                interrupted: vec![
                    crate::sleep::Interrupted {
                        id: tid_ext_r.clone(),
                        title: "External Persistent".into(),
                        requests: 1,
                        resumed: true,
                    },
                    crate::sleep::Interrupted {
                        id: tid_priv_r.clone(),
                        title: "TOP_SECRET_PRIVATE_TITLE".into(),
                        requests: 1,
                        resumed: true,
                    },
                    crate::sleep::Interrupted {
                        id: tid_local_r.clone(),
                        title: "TOP_SECRET_LOCAL_TITLE".into(),
                        requests: 1,
                        resumed: true,
                    },
                    crate::sleep::Interrupted {
                        id: tid_unshared_r.clone(),
                        title: "UNSHARED_ORDINARY_TITLE".into(),
                        requests: 1,
                        resumed: true,
                    },
                ],
            });
        }
        crate::sleep::resume_persistent(&core)?;
        {
            let store = core.state.store.lock();
            let queued = store.queued(Some(&tid_ext_r))?;
            assert_eq!(queued.len(), 1);
            let prompt = &queued[0].prompt;
            assert!(
                !prompt.contains("TOP_SECRET_PRIVATE_TITLE") && !prompt.contains(&tid_priv_r),
                "external restart notice leaked private thread: {prompt}"
            );
            assert!(
                !prompt.contains("TOP_SECRET_LOCAL_TITLE") && !prompt.contains(&tid_local_r),
                "external restart notice leaked local_only thread: {prompt}"
            );
            assert!(
                !prompt.contains("UNSHARED_ORDINARY_TITLE") && !prompt.contains(&tid_unshared_r),
                "external restart notice leaked unrelated unshared thread: {prompt}"
            );
            // Verify external `TurnShape` is strictly distinct from owner `TurnShape`
            // so owner sessions and provider-hosted search are never reused for external turns.
            let t_ext = store.thread(&tid_ext_r)?;
            let cfg = core.state.config.lock().clone();
            let owner_shape = crate::agent::TurnShape::of(&t_ext, &cfg);
            let ext_shape = crate::agent::TurnShape::of(&t_ext, &cfg).with_external_team(true);
            assert_ne!(owner_shape, ext_shape);
        }
        core.state.agent.shutdown();
    }

    // 3. Tool-start choke point (`external_team_tool_gate` wired into
    //    `RiverPilotHost::tool_unavailable`): allows while valid, refuses once revoked!
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "Running Tool Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let msg = {
            let mut store = core.state.store.lock();
            let (msg, _) = store.enqueue_request(
                &tid,
                "Running external turn".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-tool-gate".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid, Some(&msg.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
            )?;
            msg
        };
        // Active external turn: explicitly allowlisted read-only tools
        // (`read_thread`, `read_brief`, `read_file`, `view_image`) are
        // permitted while share is valid; writes, shell, subprocess search,
        // compaction, skills, PR tools, and every other unlisted tool are denied!
        for allowed in super::EXTERNAL_TEAM_ALLOWED_TOOLS {
            assert!(
                crate::agent::external_team_tool_gate(&core, &tid, allowed).is_none(),
                "allowlisted tool {allowed} should be permitted on active valid external share"
            );
        }
        for denied in [
            "compact",
            "bash",
            "search",
            "edit_file",
            "write_file",
            "skill_use",
            "team_share",
            "pr_status",
            "pr_check_log",
            "watch_pr",
            "warp",
            "delegate",
            "answer_question",
            "read_activity",
            "share_artifact",
            "set_thread_instructions",
            "persist",
            "sleep_thread",
            "scratchpad",
            "commit",
            "merge_pr",
            "future_unlisted_tool",
        ] {
            assert!(
                crate::agent::external_team_tool_gate(&core, &tid, denied)
                    .is_some_and(|r| r.contains("not allowed")),
                "non-allowlisted tool {denied} MUST be refused during external team turns"
            );
        }
        {
            let mut db = TeamSharingDb::open(root.path(), &core.state.host)?;
            db.revoke_share(&share.id)?;
        }
        // Repeated tool calls after DB-only revoke: BOTH call #1 AND call #2
        // (after call #1 settled the row to completed/canceled) MUST be refused,
        // AND `local_only` read scope MUST remain enforced until the turn ends!
        let reason1 = crate::agent::external_team_tool_gate(&core, &tid, "read_thread")
            .expect("first tool call after DB-only revoke must be refused");
        assert!(reason1.contains("revoked"), "{reason1}");
        let reason2 = crate::agent::external_team_tool_gate(&core, &tid, "read_brief")
            .expect("second tool call after DB-only revoke must STILL be refused");
        assert!(reason2.contains("revoked"), "{reason2}");
        assert!(
            core.state
                .store
                .lock()
                .is_running_external_team_turn(&tid)?,
            "local_only read scope must remain active while revoked external turn is still running"
        );
        assert_eq!(
            core.state.store.lock().request_status(&tid, &msg.id)?["outcome"],
            "canceled"
        );

        // Explicit revocation (`revoke_share_and_cancel_requests`) BEFORE the
        // first tool call: even call #1 and call #2 MUST be refused while the
        // running turn finishes!
        let tid2 = Uuid::new_v4().to_string();
        let share2 = {
            let mut store = core.state.store.lock();
            store.create(&tid2, "Explicit Revoke Tool Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid2.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (m2, _) = store.enqueue_request(
                &tid2,
                "Running external turn explicitly revoked".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share2.id.clone(),
                    request_id: "ext-tool-explicit".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid2, Some(&m2.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid2,
                "item": {"type": "message", "id": m2.id, "role": "user", "content": [{"type": "input_text", "text": m2.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid2, "status": "running", "turn": true}),
            )?;
            assert!(
                crate::team_sharing::revoke_share_and_cancel_requests(
                    root.path(),
                    &mut store,
                    &share2.id,
                )?
                .is_some()
            );
        }
        assert!(
            crate::agent::external_team_tool_gate(&core, &tid2, "read_thread")
                .is_some_and(|r| r.contains("revoked")),
            "explicit revoke must block even the first subsequent tool call"
        );
        assert!(
            crate::agent::external_team_tool_gate(&core, &tid2, "read_brief")
                .is_some_and(|r| r.contains("revoked")),
            "explicit revoke must block repeated tool calls until turn ends"
        );

        // Regression: once an external request FINISHES (`replied`), revoking
        // the share and later running an owner peer-only wake (`peer_only = true`,
        // stale `threads.requestId` still pointing at the old `replied` row)
        // MUST NOT treat the owner's wake turn as external: `read_file` AND
        // `warp` remain 100% allowed!
        let tid3 = Uuid::new_v4().to_string();
        let share3 = {
            let mut store = core.state.store.lock();
            store.create(
                &tid3,
                "Finished External Then Owner Wake",
                workspace(root.path()),
            )?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid3.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (m3, _) = store.enqueue_request(
                &tid3,
                "Finished external ask".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share3.id.clone(),
                    request_id: "ext-replied-then-wake".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid3, Some(&m3.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid3,
                "item": {"type": "message", "id": m3.id, "role": "user", "content": [{"type": "input_text", "text": m3.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid3, "status": "running", "turn": true}),
            )?;
            store.event(&json!({
                "kind": "item",
                "threadId": tid3,
                "item": {"id": "asst-3", "threadId": tid3, "kind": "assistant", "state": "complete", "text": "Done!"}
            }))?;
            store.event(&json!({"kind": "status", "threadId": tid3, "status": "idle"}))?;
            assert_eq!(store.request_status(&tid3, &m3.id)?["outcome"], "replied");
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.revoke_share(&share3.id)?;
            let mut t = store.thread(&tid3)?;
            assert_eq!(t.request_id.as_deref(), Some(m3.id.as_str()));
            t.peer_only = true;
            t.status = Status::Running;
            store.save_thread(&t)?;
            assert!(!store.is_running_external_team_turn(&tid3)?);
        }
        assert!(
            crate::agent::external_team_tool_gate(&core, &tid3, "read_file").is_none(),
            "owner peer-only wake after replied external turn must allow read_file"
        );
        assert!(
            crate::agent::external_team_tool_gate(&core, &tid3, "warp").is_none(),
            "owner peer-only wake after replied external turn must allow warp"
        );

        // Regression (owner-steer -> revoke -> tool-call): even if an owner
        // request overwrites `thread.request_id` and revoking the share settles
        // the external request row, a host bound to `session_external = true`
        // MUST STILL refuse ALL tools (`read_thread`, `bash`, `compact`)!
        let tid_steer = Uuid::new_v4().to_string();
        let share_steer = {
            let mut store = core.state.store.lock();
            store.create(&tid_steer, "Owner Steer Revoke", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_steer.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (ext_m, _) = store.enqueue_request(
                &tid_steer,
                "External work".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_steer.id.clone(),
                    request_id: "ext-steer-1".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_steer, Some(&ext_m.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_steer,
                "item": {"type": "message", "id": ext_m.id, "role": "user", "content": [{"type": "input_text", "text": ext_m.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_steer, "status": "running", "turn": true}),
            )?;
            // Simulate owner steer replacing `thread.request_id` while external
            // share is then revoked!
            let (owner_m, _) = store.enqueue_request(
                &tid_steer,
                "Owner steer".into(),
                Vec::new(),
                Vec::new(),
                Caller::User,
                None,
            )?;
            store.claim_queued(&tid_steer, Some(&owner_m.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_steer,
                "item": {"type": "message", "id": owner_m.id, "role": "user", "content": [{"type": "input_text", "text": owner_m.prompt}]}
            }))?;
            let _ = crate::team_sharing::revoke_share_and_cancel_requests(
                root.path(),
                &mut store,
                &share_steer.id,
            )?;
            // `session_for` with `owner_m.id` computes `external_team = false`
            // (so in production `reusable` kills the external session instead of
            // letting the owner steer join it).
            assert!(
                store
                    .external_team_caller_for_request(&tid_steer, &owner_m.id)?
                    .is_none()
            );
        }
        // Even if the old external host still checks a tool call, its
        // session-bound `session_external = true` MUST refuse EVERY tool!
        assert!(
            crate::agent::external_team_tool_gate_for_session(
                &core,
                &tid_steer,
                "read_thread",
                true,
            )
            .is_some_and(|r| r.contains("revoked")),
            "session-bound external host must refuse read_thread after owner steer + revoke"
        );
        assert!(
            crate::agent::external_team_tool_gate_for_session(&core, &tid_steer, "bash", true)
                .is_some_and(|r| r.contains("not allowed")),
            "session-bound external host must refuse non-allowlisted tools after owner steer + revoke"
        );
        core.state.agent.shutdown();
    }

    // 3b. Reserved delivery (`queue::submit`) of a revoked external message
    //     MUST unwind `Status::Running` back to `Idle` (not wedge the thread),
    //     AND a human message sent on a thread carrying a revoked external
    //     request MUST NOT be refused or stranded in `Sending`!
    {
        let (root, core) = crate::session_tests::core()?;
        let tid = Uuid::new_v4().to_string();
        let share = {
            let mut store = core.state.store.lock();
            store.create(&tid, "Reserved Unwind Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        // Revoke BEFORE submitting an external request via `queue::submit_as`
        // (through `enqueue_request` + reserved `deliver` via `queue::submit` on
        // a thread with a pre-revoked external request): first test human message
        // on a thread carrying a revoked active external request!
        let (ext_carried, user_msg) = {
            let mut store = core.state.store.lock();
            let (ext, _) = store.enqueue_request(
                &tid,
                "Carried external request".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share.id.clone(),
                    request_id: "ext-carried-human".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid, Some(&ext.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid,
                "item": {"type": "message", "id": ext.id, "role": "user", "content": [{"type": "input_text", "text": ext.prompt}]}
            }))?;
            // Simulate restart leaving `ext` active while thread is Disconnected.
            let mut t = store.thread(&tid)?;
            t.status = Status::Disconnected;
            store.save_thread(&t)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.revoke_share(&share.id)?;
            let (u, _) = store.enqueue_request(
                &tid,
                "user one".into(),
                Vec::new(),
                Vec::new(),
                Caller::User,
                None,
            )?;
            let claimed_u = store.claim_queued(&tid, Some(&u.id))?.unwrap();
            (ext, claimed_u)
        };
        // Authorizing the human message MUST cancel the stale carried external
        // row and ADMIT the human message (`Ok(true)`), NEVER stranding it in Sending!
        {
            let cfg = core.state.config.lock().team_sharing;
            let mut store = core.state.store.lock();
            assert!(
                crate::team_sharing::authorize_external_team_turn(
                    root.path(),
                    &cfg,
                    &mut store,
                    &tid,
                    Some(&user_msg.id),
                )?,
                "unrelated human message must be admitted after canceling stale carried external request"
            );
            assert_eq!(
                store.request_status(&tid, &ext_carried.id)?["outcome"],
                "canceled"
            );
            assert_eq!(store.queued(Some(&tid))?.len(), 1);
            assert_eq!(store.queued(Some(&tid))?[0].id, user_msg.id);
        }

        // Now test reserved delivery unwind through real `queue::submit` of a
        // persistent restart notice on a thread carrying a revoked external
        // request: `submit` reserves `Status::Running`, `admit_turn` refuses it,
        // and `deliver` MUST unwind `Status::Running` back to `Status::Idle`!
        let tid_res = Uuid::new_v4().to_string();
        let share_res = {
            let mut store = core.state.store.lock();
            store.create(&tid_res, "Reserved Notice Unwind", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_res.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (ext, _) = store.enqueue_request(
                &tid_res,
                "Active external before reserved restart".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_res.id.clone(),
                    request_id: "ext-res-unwind".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_res, Some(&ext.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_res,
                "item": {"type": "message", "id": ext.id, "role": "user", "content": [{"type": "input_text", "text": ext.prompt}]}
            }))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.revoke_share(&share_res.id)?;
        }
        let epochs = core.state.agent.epochs(&tid_res);
        let (_, handle) = crate::queue::submit(
            &core,
            &tid_res,
            "Restart notice".into(),
            Vec::new(),
            Vec::new(),
            crate::queue::Delivery::Queue,
            crate::queue::RequestOrigin::Scheduled {
                notice: crate::message::Notice::Restart {
                    text: "Restart notice".into(),
                },
                request: None,
            },
            epochs,
        )?;
        handle.await??;
        assert_eq!(core.state.agent.admissions(&tid_res), 0);
        assert_eq!(
            core.state.store.lock().thread(&tid_res)?.status,
            Status::Idle,
            "refusing a reserved delivery must unwind Status::Running back to Idle"
        );
        core.state.agent.shutdown();
    }

    // 4. Restart -> recovery (`resume = true`) -> failure -> rollback:
    //    redundant recovery row MUST preserve `"failed"` outcome (NOT `"replied"`)
    //    so `user_version` stays 6 and pre-Team rollback cannot open/resume!
    {
        let root = tempfile::tempdir()?;
        let mut store = Store::open(root.path())?;
        let tid = Uuid::new_v4().to_string();
        store.create(&tid, "Recovery Failure Fence", workspace(root.path()))?;
        let caller = Caller::ExternalTeam {
            peer_id: "peer-1".into(),
            share_id: "share-rec-fail".into(),
            request_id: "ext-rec-fail".into(),
            email: None,
            company_domain: None,
            verified_org: true,
        };
        let (orig, _) = store.enqueue_request(
            &tid,
            "Original before crash".into(),
            Vec::new(),
            Vec::new(),
            caller.clone(),
            None,
        )?;
        store.claim_queued(&tid, Some(&orig.id))?;
        store.event(&json!({
            "kind": "modelItem",
            "threadId": tid,
            "item": {"type": "message", "id": orig.id, "role": "user", "content": [{"type": "input_text", "text": orig.prompt}]}
        }))?;
        store.event(
            &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
        )?;
        // Real daemon restart (`Store::open`): marks the running thread
        // `disconnected` with an interruption event while keeping `orig` active.
        drop(store);
        let mut store = Store::open(root.path())?;
        let (rec, _) = store.enqueue_resume(&tid, Uuid::new_v4().to_string())?;
        store.claim_queued(&tid, Some(&rec.id))?;
        store.event(&json!({
            "kind": "modelItem",
            "threadId": tid,
            "item": {"type": "message", "id": rec.id, "role": "user", "content": [{"type": "input_text", "text": rec.prompt}]}
        }))?;
        store.event(
            &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
        )?;
        // Recovery itself fails!
        store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
        assert_eq!(
            store.thread(&tid)?.request_id.as_deref(),
            Some(rec.id.as_str())
        );
        assert_eq!(
            store.request_status(&tid, &rec.id)?["outcome"],
            "failed",
            "redundant recovery row must record 'failed', never 'replied', when recovery fails"
        );
        assert_eq!(
            user_version(&store)?,
            6,
            "failed recovery of an external request must stay fenced at user_version=6"
        );
    }

    // 5. Running-cancel -> disconnect -> `migrate::forget_team` clears `team_state`
    //    completely and drops `user_version` to 2!
    {
        let root = tempfile::tempdir()?;
        let mut store = Store::open(root.path())?;
        let tid = Uuid::new_v4().to_string();
        store.create(&tid, "Running Cancel Forget", workspace(root.path()))?;
        let (msg, _) = store.enqueue_request(
            &tid,
            "Running before cancel then crash".into(),
            Vec::new(),
            Vec::new(),
            Caller::ExternalTeam {
                peer_id: "peer-1".into(),
                share_id: "share-run-cancel".into(),
                request_id: "ext-run-cancel".into(),
                email: None,
                company_domain: None,
                verified_org: true,
            },
            None,
        )?;
        store.claim_queued(&tid, Some(&msg.id))?;
        store.event(&json!({
            "kind": "modelItem",
            "threadId": tid,
            "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
        }))?;
        store.event(
            &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
        )?;
        assert_eq!(
            store.cancel_external_team_requests_for_share("share-run-cancel")?,
            1
        );
        store.event(&json!({"kind": "status", "threadId": tid, "status": "disconnected"}))?;
        assert_eq!(user_version(&store)?, 6);
        assert!(!crate::migrate::team_state(root.path())?.is_empty());
        drop(store);
        let _ = crate::migrate::forget_team(root.path())?;
        assert!(
            crate::migrate::team_state(root.path())?.is_empty(),
            "forget_team must leave migrate::team_state completely empty"
        );
        let reopened = Store::open(root.path())?;
        assert_eq!(user_version(&reopened)?, 2);
    }

    // 6. Ordinary thread actively executing `Caller::ExternalTeam` CANNOT read
    //    or list `local_only` OR `private` threads, transcripts, briefs,
    //    `read_activity`, `answer_question`, or delegate via `warp`.
    {
        let (root, core) = crate::session_tests::core()?;
        let ext_tid = Uuid::new_v4().to_string();
        let child_tid = Uuid::new_v4().to_string();
        let mem_child_tid = Uuid::new_v4().to_string();
        let local_tid = Uuid::new_v4().to_string();
        let private_tid = Uuid::new_v4().to_string();
        let normal_tid = Uuid::new_v4().to_string();
        let (local_brief_id, normal_brief_id, child_brief_id) = {
            let mut store = core.state.store.lock();
            store.create(&ext_tid, "Active External Thread", workspace(root.path()))?;
            store.create(&child_tid, "Eligible Child Thread", workspace(root.path()))?;
            store.create(
                &mem_child_tid,
                "Memory Child Thread",
                workspace(root.path()),
            )?;
            store.create(&local_tid, "Local Only Secret", workspace(root.path()))?;
            store.create(&private_tid, "Private Secret", workspace(root.path()))?;
            store.create(
                &normal_tid,
                "Unrelated Owner Thread",
                workspace(root.path()),
            )?;
            for cid in [&child_tid, &mem_child_tid] {
                let mut ct = store.thread(cid)?;
                ct.parent = Some(ext_tid.clone());
                store.save_thread(&ct)?;
            }
            let mem_child = store.thread(&mem_child_tid)?;
            let _ = store.mark_memory_exposed(&mem_child)?;
            store.set_flag(&local_tid, LOCAL_ONLY_FLAG, true)?;
            store.set_flag(&private_tid, "private", true)?;
            store.event(&json!({
                "kind": "item",
                "threadId": private_tid,
                "item": {"id": "priv-1", "threadId": private_tid, "kind": "user", "state": "complete", "text": "top secret private transcript"}
            }))?;
            let lb = store.create_brief(
                &local_tid,
                json!({"title": "Secret Local Brief", "summary": "local only", "text": "do not leak"}),
            )?;
            let nb = store.create_brief(
                &normal_tid,
                json!({"title": "Unrelated Owner Brief", "summary": "unshared", "text": "must stay hidden"}),
            )?;
            let cb = store.create_brief(
                &child_tid,
                json!({"title": "Shared Child Brief", "summary": "subthread ok", "text": "visible"}),
            )?;
            let (msg, _) = store.enqueue_request(
                &ext_tid,
                "External turn trying to read restricted threads".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: "share-read-scope".into(),
                    request_id: "ext-read-scope".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&ext_tid, Some(&msg.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": ext_tid,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": ext_tid, "status": "running", "turn": true}),
            )?;
            assert!(
                crate::modules::allow_thread_read(&store, &ext_tid, &local_tid).is_err(),
                "active ExternalTeam turn must NOT read a local_only thread"
            );
            assert!(
                crate::modules::allow_thread_read(&store, &ext_tid, &private_tid).is_err(),
                "active ExternalTeam turn must NOT read a private thread"
            );
            assert!(
                crate::modules::allow_thread_read(&store, &ext_tid, &normal_tid).is_err(),
                "active ExternalTeam turn must NOT read an unrelated unshared thread"
            );
            assert!(
                crate::modules::allow_thread_read(&store, &ext_tid, &mem_child_tid).is_err(),
                "active ExternalTeam turn must NOT read a child thread with withheld memory"
            );
            assert!(
                crate::modules::allow_thread_read(&store, &ext_tid, &child_tid).is_ok(),
                "active ExternalTeam turn may read its own eligible non-blocked descendant"
            );
            let normal_thread = store.thread(&normal_tid)?;
            assert!(
                crate::modules::allow_warp_send(&store, &ext_tid, &normal_thread).is_err(),
                "active ExternalTeam turn must NOT message or delegate via warp"
            );
            let allowed = crate::modules::readable_threads(&store, &ext_tid)?
                .expect("active ExternalTeam turn must be read-scoped");
            assert!(!allowed.contains(&local_tid));
            assert!(!allowed.contains(&private_tid));
            assert!(!allowed.contains(&normal_tid));
            assert!(!allowed.contains(&mem_child_tid));
            assert!(allowed.contains(&ext_tid));
            assert!(allowed.contains(&child_tid));
            (
                lb["id"].as_str().unwrap().to_owned(),
                nb["id"].as_str().unwrap().to_owned(),
                cb["id"].as_str().unwrap().to_owned(),
            )
        };
        let priv_err = crate::workflow::execute(
            &core,
            &ext_tid,
            "details",
            json!({"id": private_tid, "view": "transcript"}),
            true,
        )
        .await
        .expect_err("active ExternalTeam turn must NOT read a private thread's transcript");
        assert!(
            priv_err.to_string().contains("only read the shared thread"),
            "{priv_err:#}"
        );
        let unshared_err = crate::workflow::execute(
            &core,
            &ext_tid,
            "details",
            json!({"id": normal_tid, "view": "transcript"}),
            true,
        )
        .await
        .expect_err(
            "active ExternalTeam turn must NOT read an unrelated unshared thread's transcript",
        );
        assert!(
            unshared_err
                .to_string()
                .contains("only read the shared thread"),
            "{unshared_err:#}"
        );
        let aq_err = crate::workflow::execute(
            &core,
            &ext_tid,
            "answer_question",
            json!({"action": "read", "thread": normal_tid}),
            true,
        )
        .await
        .expect_err("active ExternalTeam turn must NOT invoke answer_question");
        assert!(
            aq_err.to_string().contains("External team turns cannot"),
            "{aq_err:#}"
        );
        let act_err = crate::workflow::execute(
            &core,
            &ext_tid,
            "activity",
            json!({"from": "2026-01-01T00:00:00Z", "to": "2027-01-01T00:00:00Z"}),
            true,
        )
        .await
        .expect_err("active ExternalTeam turn must NOT read cross-thread activity");
        assert!(
            act_err.to_string().contains("External team turns cannot"),
            "{act_err:#}"
        );
        assert!(
            crate::warps::execute(
                &core,
                &ext_tid,
                json!({"op": "spawn", "title": "Child", "prompt": "read secret"}),
            )
            .await
            .is_err(),
            "active ExternalTeam turn must NOT spawn a child thread via warp"
        );
        assert!(
            briefs::read_for(&core, Some(&ext_tid), json!({"id": local_brief_id}))
                .await
                .is_err(),
            "active ExternalTeam turn must NOT read a brief owned by a local_only thread"
        );
        assert!(
            briefs::read_for(&core, Some(&ext_tid), json!({"id": normal_brief_id}))
                .await
                .is_err(),
            "active ExternalTeam turn must NOT read a brief owned by an unrelated unshared thread"
        );
        assert!(
            briefs::read_for(&core, Some(&ext_tid), json!({"id": child_brief_id}))
                .await
                .is_ok(),
            "active ExternalTeam turn may read a brief owned by its eligible child subthread"
        );
        let listed = briefs::read_for(&core, Some(&ext_tid), json!({})).await?;
        let listed_ids: Vec<&str> = listed["briefs"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|b| b["id"].as_str())
            .collect();
        assert!(!listed_ids.contains(&local_brief_id.as_str()));
        assert!(!listed_ids.contains(&normal_brief_id.as_str()));
        assert!(listed_ids.contains(&child_brief_id.as_str()));
        core.state.agent.shutdown();
    }

    // 7. Exhaustive structural source-guard: `count_admission(` exists ONLY in
    //    `agent.rs` (inside `Agent::admit_turn`), and `admit_turn(` is invoked
    //    ONLY in `agent.rs` (`start_admitted`) and `action.rs` (`action::send`).
    {
        let src_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut count_files = BTreeSet::new();
        let mut admit_files = BTreeSet::new();
        fn visit(
            dir: &std::path::Path,
            count_files: &mut BTreeSet<String>,
            admit_files: &mut BTreeSet<String>,
        ) -> Result<()> {
            for entry in fs_err::read_dir(dir)? {
                let path = entry?.path();
                if path.is_dir() {
                    visit(&path, count_files, admit_files)?;
                } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
                    let name = path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("")
                        .to_owned();
                    if name.ends_with("_tests.rs") || name == "tests.rs" {
                        continue;
                    }
                    let text = fs_err::read_to_string(&path)?;
                    if text.contains("count_admission(") {
                        count_files.insert(name.clone());
                    }
                    if text.contains("admit_turn(") {
                        admit_files.insert(name);
                    }
                }
            }
            Ok(())
        }
        visit(&src_dir, &mut count_files, &mut admit_files)?;
        assert_eq!(
            count_files,
            BTreeSet::from(["agent.rs".to_owned()]),
            "count_admission must live strictly inside Agent::admit_turn in agent.rs"
        );
        let agent_src = fs_err::read_to_string(src_dir.join("agent.rs"))?;
        let count_calls = agent_src.matches("self.count_admission(").count();
        assert_eq!(
            count_calls, 1,
            "agent.rs must call self.count_admission(...) in exactly ONE place (Agent::admit_turn)"
        );
        assert_eq!(
            admit_files,
            BTreeSet::from(["action.rs".to_owned(), "agent.rs".to_owned()]),
            "every turn admission path must route through Agent::admit_turn"
        );
    }

    // 8. Persistent thread interrupted by Stop All while running an external
    //    turn: `Action::ResumeAll` refuses if share was revoked (never falling
    //    back to a `Caller::User` tick), and preserves `Caller::ExternalTeam`
    //    when still authorized!
    {
        let (root, core) = crate::session_tests::core()?;
        let tid_rev = Uuid::new_v4().to_string();
        let share_rev = {
            let mut store = core.state.store.lock();
            store.create(
                &tid_rev,
                "Persistent StopAll Revoked",
                workspace(root.path()),
            )?;
            let mut t = store.thread(&tid_rev)?;
            t.persistent = Some(crate::model::Persistence {
                tick_secs: 3600,
                failures: 0,
                quiet_ticks: 0,
                tick_backoff_max_minutes: None,
                retry_after: None,
                last_failure: None,
            });
            store.save_thread(&t)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_rev.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        let orig_rev = {
            let mut store = core.state.store.lock();
            let (m, _) = store.enqueue_request(
                &tid_rev,
                "Persistent external hit by Stop All".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_rev.id.clone(),
                    request_id: "ext-persist-stopall".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_rev, Some(&m.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_rev,
                "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": m.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_rev, "status": "running", "turn": true}),
            )?;
            let mut t = store.thread(&tid_rev)?;
            t.interrupted_by_all = true;
            t.stopped_by_all = true;
            t.queue_paused = true;
            store.save_thread(&t)?;
            store.event(&json!({"kind": "status", "threadId": tid_rev, "status": "idle"}))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.revoke_share(&share_rev.id)?;
            m
        };
        let _ = crate::action::dispatch(&core, Actor::User, Action::ResumeAll).await?;
        assert_eq!(core.state.agent.admissions(&tid_rev), 0);
        {
            let store = core.state.store.lock();
            assert_eq!(
                store.request_status(&tid_rev, &orig_rev.id)?["outcome"],
                "canceled",
                "ResumeAll on revoked Stop-All persistent external thread must cancel it"
            );
            assert!(store.carried_external_team_caller(&tid_rev)?.is_none());
            // Thread stays paused (no Caller::User tick scheduled to resume revoked work)!
            let t_after = store.thread(&tid_rev)?;
            assert!(t_after.queue_paused);
            assert!(t_after.sleep.is_none());
            assert_eq!(user_version(&store)?, 2);
        }

        // Authorized persistent Stop-All + `Action::ResumeAll` MUST enqueue
        // recovery WITH `Caller::ExternalTeam` (NOT fall back to Caller::User)!
        let tid_auth = Uuid::new_v4().to_string();
        let share_auth = {
            let mut store = core.state.store.lock();
            store.create(
                &tid_auth,
                "Persistent StopAll Authorized",
                workspace(root.path()),
            )?;
            let mut t = store.thread(&tid_auth)?;
            t.persistent = Some(crate::model::Persistence {
                tick_secs: 3600,
                failures: 0,
                quiet_ticks: 0,
                tick_backoff_max_minutes: None,
                retry_after: None,
                last_failure: None,
            });
            store.save_thread(&t)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_auth.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (m, _) = store.enqueue_request(
                &tid_auth,
                "Authorized persistent external hit by Stop All".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_auth.id.clone(),
                    request_id: "ext-persist-stopall-auth".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_auth, Some(&m.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_auth,
                "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": m.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_auth, "status": "running", "turn": true}),
            )?;
            let mut t = store.thread(&tid_auth)?;
            t.interrupted_by_all = true;
            t.stopped_by_all = true;
            t.queue_paused = true;
            store.save_thread(&t)?;
            store.event(&json!({"kind": "status", "threadId": tid_auth, "status": "idle"}))?;
            assert!(store.carried_external_team_caller(&tid_auth)?.is_some());
            store.mark_interrupted_for_recovery(&tid_auth)?;
            let (resumed, _) = store.enqueue_resume(&tid_auth, Uuid::new_v4().to_string())?;
            let resumed_meta = store
                .external_team_caller_for_request(&tid_auth, &resumed.id)?
                .expect(
                    "authorized persistent Stop-All recovery must preserve Caller::ExternalTeam",
                );
            assert_eq!(resumed_meta.caller.share_id, share_auth.id);
        }

        // Personal memory consent:
        // (a) Enqueue refuses when thread already consumed unshared memory.
        // (b) Admission (`authorize_external_team_request`) ALSO refuses when
        //     an intervening owner turn injects unshared memory AFTER enqueue!
        let mem_tid = Uuid::new_v4().to_string();
        let mem_share = {
            let mut store = core.state.store.lock();
            store.create(&mem_tid, "Memory Exposed Thread", workspace(root.path()))?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: mem_tid.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (queued_before_mem, _) = store.enqueue_request(
                &mem_tid,
                "Queued before owner injects memory".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: mem_share.id.clone(),
                    request_id: "ext-mem-race".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            let t = store.thread(&mem_tid)?;
            let _ = store.mark_memory_exposed(&t)?;
            assert!(
                !crate::team_sharing::authorize_external_team_request(
                    root.path(),
                    &TeamSharingConfig::default(),
                    &mut store,
                    &mem_tid,
                    &queued_before_mem.id,
                )?,
                "admission must refuse queued external request after intervening owner turn injects unshared memory"
            );
            assert_eq!(
                store.request_status(&mem_tid, &queued_before_mem.id)?["outcome"],
                "canceled"
            );
            assert!(
                crate::team_sharing::preflight_share_thread_with_store(&store, &t).is_err(),
                "thread with unconsented consumed memory must refuse team sharing"
            );
            assert!(
                store
                    .enqueue_request(
                        &mem_tid,
                        "External ask on memory thread".into(),
                        Vec::new(),
                        Vec::new(),
                        Caller::ExternalTeam {
                            peer_id: "peer-1".into(),
                            share_id: mem_share.id.clone(),
                            request_id: "ext-mem".into(),
                            email: None,
                            company_domain: None,
                            verified_org: true,
                        },
                        None,
                    )
                    .is_err()
            );
            store.set_memory_shared(&mem_tid, true)?;
            assert!(crate::team_sharing::preflight_share_thread_with_store(&store, &t).is_ok());
        }

        // Archive export & restore quiesce resumable `externalTeamCaller` rows
        // AND strip their queued messages from `details.queued` so neither
        // schema-4 archives nor restored stores can execute external work!
        let arch_tid = Uuid::new_v4().to_string();
        let (raw_manifest, queued_ext_id) = {
            let mut store = core.state.store.lock();
            store.create(
                &arch_tid,
                "Archived StopAll External",
                workspace(root.path()),
            )?;
            let (m, _) = store.enqueue_request(
                &arch_tid,
                "External hit by Stop All before archive".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: "share-arch".into(),
                    request_id: "ext-arch".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&arch_tid, Some(&m.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": arch_tid,
                "item": {"type": "message", "id": m.id, "role": "user", "content": [{"type": "input_text", "text": m.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": arch_tid, "status": "running", "turn": true}),
            )?;
            let mut t = store.thread(&arch_tid)?;
            t.interrupted_by_all = true;
            t.stopped_by_all = true;
            t.queue_paused = true;
            store.save_thread(&t)?;
            store.event(&json!({"kind": "status", "threadId": arch_tid, "status": "idle"}))?;
            let (qext, _) = store.enqueue_request(
                &arch_tid,
                "Queued external message before archive".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: "share-arch".into(),
                    request_id: "ext-arch-queued".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            let mut manifest = store.manifest(&arch_tid)?;
            assert_eq!(manifest["details"]["requests"][0]["outcome"], "canceled");
            assert_eq!(manifest["details"]["requests"][1]["outcome"], "canceled");
            assert_eq!(
                manifest["details"]["queued"].as_array().map(Vec::len),
                Some(0),
                "exported archive must strip queued external messages from details.queued"
            );
            assert_eq!(manifest["details"]["thread"]["interruptedByAll"], false);
            manifest["details"]["requests"][0]["outcome"] = json!("stopped");
            manifest["details"]["thread"]["interruptedByAll"] = json!(true);
            manifest["details"]["thread"]["status"] = json!("disconnected");
            manifest["details"]["queued"] = json!([serde_json::to_value(&qext)?]);
            (manifest, qext.id)
        };
        let arch_dir = tempfile::tempdir()?;
        let manifest_path = arch_dir.path().join("manifest.json");
        fs_err::write(&manifest_path, serde_json::to_vec(&raw_manifest)?)?;
        let restore_root = tempfile::tempdir()?;
        let mut restored_store = Store::open(restore_root.path())?;
        let restored = restored_store.restore_archive(&manifest_path)?;
        assert!(!restored.interrupted_by_all);
        assert!(
            restored_store
                .queued(Some(&arch_tid))?
                .iter()
                .all(|m| m.id != queued_ext_id),
            "restore_archive must strip queued messages belonging to quiesced external requests"
        );
        assert!(
            restored_store
                .enqueue_resume(&arch_tid, Uuid::new_v4().to_string())
                .is_err(),
            "restored archive with externalTeamCaller must NOT be resumable"
        );
        assert_eq!(user_version(&restored_store)?, 2);

        // 9a. Queued prompt link expansion (`message::queued_prompt` called
        //     while the external request is in `queued_messages.state = 'sending'`
        //     and `requests.state = 'queued'`) MUST enforce external read scope
        //     and refuse expanding links to unrelated unshared threads!
        let unshared_link_tid = Uuid::new_v4().to_string();
        let link_shared_tid = Uuid::new_v4().to_string();
        {
            let mut store = core.state.store.lock();
            store.create(
                &unshared_link_tid,
                "Unshared Secret Thread",
                workspace(root.path()),
            )?;
            store.event(&json!({
                "kind": "item",
                "threadId": unshared_link_tid,
                "item": {
                    "id": "u-1",
                    "threadId": unshared_link_tid,
                    "kind": "user",
                    "state": "complete",
                    "text": "SECRET_UNSHARED_ITEM_TEXT"
                }
            }))?;
            store.create(
                &link_shared_tid,
                "Shared Link Target",
                workspace(root.path()),
            )?;
            let mut t = store.thread(&link_shared_tid)?;
            t.draft = "OWNER_DRAFT_SECRET".into();
            store.save_thread(&t)?;
            // Use the real `update_instructions` and `set_scratchpad` mutations
            // so `journal` rows (e.g. `settings` entries with `instructions`) are
            // recorded just as in production and must be redacted too!
            store.update_instructions(
                &link_shared_tid,
                "",
                None,
                Some("OWNER_INSTR_SECRET"),
                None,
            )?;
            store.set_scratchpad(&link_shared_tid, "OWNER_SCRATCH_SECRET", 0)?;
            let (msg, _) = store.enqueue_request(
                &link_shared_tid,
                format!("Read this [secret](item:{unshared_link_tid}/u-1)"),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: "share-link".into(),
                    request_id: "ext-link-expand".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            let claimed = store
                .claim_queued(&link_shared_tid, Some(&msg.id))?
                .expect("claimed external message");
            // Request is still `queued`, message is `sending`: external scope MUST ALREADY apply!
            assert!(
                store.is_running_external_team_turn(&link_shared_tid)?,
                "sending external request must activate external read scope before modelItem"
            );
            let expanded = crate::message::queued_prompt(&store, &claimed)?;
            assert!(
                !expanded.contains("SECRET_UNSHARED_ITEM_TEXT"),
                "queued_prompt expanded unshared item link during sending external request: {expanded}"
            );
            // Now enter the active turn so `workflow::execute(..., "details")` runs
            // the full live `active_turn` path against `link_shared_tid` itself!
            store.event(&json!({
                "kind": "modelItem",
                "threadId": link_shared_tid,
                "item": {"type": "message", "id": msg.id, "role": "user", "content": [{"type": "input_text", "text": msg.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": link_shared_tid, "status": "running", "turn": true}),
            )?;
        }

        // 9b. `read_thread(view=records)` (`workflow::execute(..., "details")`)
        //     on the shared thread ITSELF (`id == caller`) during an external
        //     turn MUST redact owner-only fields (`draft`, `instructions`,
        //     `instructionsFile`, `scratchpad`, `scratchpadRevision`, `cwd`)!
        let self_records = crate::workflow::execute(
            &core,
            &link_shared_tid,
            "details",
            json!({"view": "records"}),
            true,
        )
        .await?;
        let self_json = serde_json::to_string(&self_records)?;
        assert!(!self_json.contains("OWNER_DRAFT_SECRET"), "{self_json}");
        assert!(!self_json.contains("OWNER_INSTR_SECRET"), "{self_json}");
        assert!(!self_json.contains("OWNER_SCRATCH_SECRET"), "{self_json}");
        assert!(
            !self_json.contains(&root.path().display().to_string()),
            "owner workspace path leaked in external read_thread(records): {self_json}"
        );
        assert!(self_records["thread"].get("draft").is_none());
        assert!(self_records["thread"].get("instructions").is_none());
        assert!(self_records["thread"].get("scratchpad").is_none());
        assert!(self_records["thread"].get("cwd").is_none());
        assert_eq!(self_records["workspaces"], json!([]));

        core.state.agent.shutdown();
    }

    // 10. Failure -> armed recovery timer -> revocation -> due tick:
    //     revoking a failed persistent external turn MUST disarm `sleep`,
    //     pause the queue, drop `user_version` to 2, and cause
    //     `wake_requests_due` to return 0 messages (never starting a Caller::User tick)!
    {
        let (root, core) = crate::session_tests::core()?;
        let tid_tick_rev = Uuid::new_v4().to_string();
        let share_tick_rev = {
            let mut store = core.state.store.lock();
            store.create(
                &tid_tick_rev,
                "Failed Persistent Timer Revoke",
                workspace(root.path()),
            )?;
            let mut t = store.thread(&tid_tick_rev)?;
            t.persistent = Some(crate::model::Persistence {
                tick_secs: 60,
                failures: 0,
                quiet_ticks: 0,
                tick_backoff_max_minutes: None,
                retry_after: None,
                last_failure: None,
            });
            store.save_thread(&t)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_tick_rev.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?
        };
        {
            let mut store = core.state.store.lock();
            let (ext_f, _) = store.enqueue_request(
                &tid_tick_rev,
                "Persistent external that fails".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_tick_rev.id.clone(),
                    request_id: "ext-fail-timer".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_tick_rev, Some(&ext_f.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_tick_rev,
                "item": {"type": "message", "id": ext_f.id, "role": "user", "content": [{"type": "input_text", "text": ext_f.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_tick_rev, "status": "running", "turn": true}),
            )?;
            store
                .event(&json!({"kind": "status", "threadId": tid_tick_rev, "status": "failed"}))?;
            let mut failed_t = store.thread(&tid_tick_rev)?;
            if failed_t.sleep.is_none() {
                store.arm_tick(&mut failed_t)?;
                store.save_thread(&failed_t)?;
            }
            assert!(
                store.thread(&tid_tick_rev)?.sleep.is_some(),
                "sanity check: failed persistent thread must have armed recovery timer"
            );
            assert_eq!(user_version(&store)?, 6);
            let _ = crate::team_sharing::revoke_share_and_cancel_requests(
                root.path(),
                &mut store,
                &share_tick_rev.id,
            )?;
            let after_rev = store.thread(&tid_tick_rev)?;
            assert!(
                after_rev.sleep.is_none(),
                "revocation must disarm the recovery timer"
            );
            assert!(
                after_rev.queue_paused,
                "revocation must pause a persistent thread after clearing its recovery timer"
            );
            assert_eq!(user_version(&store)?, 2);
            let due = store.wake_requests_due("2099-01-01T00:00:00Z")?;
            assert!(
                due.iter().all(|(t, _)| t.id != tid_tick_rev),
                "wake_requests_due must NOT wake a revoked persistent external thread as Caller::User"
            );

            // 10b. Running persistent external turn -> revoke WHILE RUNNING
            //      (no armed sleep yet) -> subsequent `Status::Idle` -> MUST NOT
            //      arm a `Caller::User` tick over the revoked external history!
            let tid_run_rev = Uuid::new_v4().to_string();
            store.create(
                &tid_run_rev,
                "Running Persistent Revoke Then Idle",
                workspace(root.path()),
            )?;
            let mut rt = store.thread(&tid_run_rev)?;
            rt.persistent = Some(crate::model::Persistence {
                tick_secs: 60,
                failures: 0,
                quiet_ticks: 0,
                tick_backoff_max_minutes: None,
                retry_after: None,
                last_failure: None,
            });
            store.save_thread(&rt)?;
            let mut db = TeamSharingDb::open(root.path(), &store.host)?;
            let share_run_rev = db.upsert_share(UpsertShareInput {
                id: None,
                target_kind: ShareTargetKind::Thread,
                target_id: tid_run_rev.clone(),
                host_ids: vec![store.host.clone()],
                audience_kind: AudienceKind::Org,
                permission: SharePermission::Write,
                writes_paused: false,
                acl: Vec::new(),
            })?;
            let (ext_r, _) = store.enqueue_request(
                &tid_run_rev,
                "Running persistent external".into(),
                Vec::new(),
                Vec::new(),
                Caller::ExternalTeam {
                    peer_id: "peer-1".into(),
                    share_id: share_run_rev.id.clone(),
                    request_id: "ext-run-revoke-idle".into(),
                    email: None,
                    company_domain: None,
                    verified_org: true,
                },
                None,
            )?;
            store.claim_queued(&tid_run_rev, Some(&ext_r.id))?;
            store.event(&json!({
                "kind": "modelItem",
                "threadId": tid_run_rev,
                "item": {"type": "message", "id": ext_r.id, "role": "user", "content": [{"type": "input_text", "text": ext_r.prompt}]}
            }))?;
            store.event(
                &json!({"kind": "status", "threadId": tid_run_rev, "status": "running", "turn": true}),
            )?;
            assert!(store.thread(&tid_run_rev)?.sleep.is_none());
            let _ = crate::team_sharing::revoke_share_and_cancel_requests(
                root.path(),
                &mut store,
                &share_run_rev.id,
            )?;
            assert!(
                store.thread(&tid_run_rev)?.queue_paused,
                "revoking a running persistent external turn must pause the queue"
            );
            store.event(&json!({"kind": "status", "threadId": tid_run_rev, "status": "idle"}))?;
            let after_idle = store.thread(&tid_run_rev)?;
            assert!(
                after_idle.sleep.is_none(),
                "Idle after mid-turn external revocation must NOT arm a Caller::User tick"
            );
            assert!(after_idle.queue_paused);
            assert_eq!(user_version(&store)?, 2);
            let due2 = store.wake_requests_due("2099-01-01T00:00:00Z")?;
            assert!(
                due2.iter().all(|(t, _)| t.id != tid_run_rev),
                "wake_requests_due must NOT restart revoked running persistent external turn"
            );
        }

        core.state.agent.shutdown();
    }

    Ok(())
}

#[tokio::test]
async fn deny_by_default_external_projection_covers_all_item_and_journal_kinds_and_remote_reads()
-> Result<()> {
    use crate::model::ItemKind;
    use crate::records::ThreadView;
    use crate::team_sharing::{
        EXTERNAL_TEAM_ALLOWED_ITEM_KINDS, EXTERNAL_TEAM_ALLOWED_JOURNAL_KINDS,
        project_external_item, project_external_journal_entry,
    };

    // 1. Exhaustive ItemKind coverage: an exhaustive match ensures any newly
    //    added `ItemKind` variant forces this test to verify its handling, and
    //    every non-allowlisted or unknown kind MUST produce `None`.
    let all_item_kinds = [
        ItemKind::System,
        ItemKind::User,
        ItemKind::Peer,
        ItemKind::Assistant,
        ItemKind::Reasoning,
        ItemKind::Tool,
        ItemKind::Error,
        ItemKind::Approval,
        ItemKind::Question,
        ItemKind::Compaction,
    ];
    for kind in all_item_kinds {
        // Compile-time exhaustiveness guard over every `ItemKind` variant.
        let expect_allowed = match kind {
            ItemKind::User | ItemKind::Assistant => true,
            ItemKind::System
            | ItemKind::Peer
            | ItemKind::Reasoning
            | ItemKind::Tool
            | ItemKind::Error
            | ItemKind::Approval
            | ItemKind::Question
            | ItemKind::Compaction => false,
        };
        let kind_str = serde_json::to_value(kind)?.as_str().unwrap().to_owned();
        let raw = json!({
            "id": "i-1",
            "seq": 42,
            "kind": kind_str,
            "text": "body",
            "at": "2026-12-16T00:00:00Z",
            "state": "complete",
            "from": "external:peer-1",
            "tool": {"name": "bash", "output": "LEAK_TOOL_OUTPUT"},
            "cwd": "/secret/owner/path",
            "extraUnknownField": "LEAK_EXTRA"
        });
        let projected = project_external_item(&raw);
        assert_eq!(
            projected.is_some(),
            expect_allowed,
            "ItemKind::{kind:?} ({kind_str}) allowlist mismatch"
        );
        if let Some(out) = projected {
            assert!(EXTERNAL_TEAM_ALLOWED_ITEM_KINDS.contains(&kind_str.as_str()));
            let obj = out.as_object().expect("projected item object");
            assert!(obj.get("tool").is_none());
            assert!(obj.get("cwd").is_none());
            assert!(obj.get("extraUnknownField").is_none());
        }
    }
    // Scheduled user notices (ticks / restarts) and unknown future kinds MUST drop!
    assert!(
        project_external_item(&json!({
            "id": "sched-1",
            "kind": "user",
            "scheduled": true,
            "text": "Restart notice"
        }))
        .is_none()
    );
    assert!(
        project_external_item(&json!({
            "id": "future-1",
            "kind": "future_unknown_item_kind",
            "text": "secret"
        }))
        .is_none()
    );

    // 2. Journal-kind coverage: known core journal kinds (plus synthetic
    //    unknown kinds) pass through the single projector; only explicit
    //    allowlisted kinds pass and `data` is NEVER emitted.
    let tested_journal_kinds = [
        "settings",
        "created",
        "worktree",
        "workspace",
        "setup",
        "memory_choice",
        "memory_sharing",
        "memory_exposure",
        "kill",
        "stop_all",
        "commit",
        "git",
        "forked",
        "delivery_error",
        "acknowledged",
        "note",
        "probe",
        "spawn",
        "warp",
        "failed",
        "imported",
        "moved",
        "resolved",
        "plan_delegated",
        "alert_dismissed",
        "milestone",
        "plan",
        "brief",
        "request_settled",
        "future_unknown_journal_kind",
    ];
    for kind in tested_journal_kinds {
        let raw = json!({
            "id": 7,
            "at": "2026-12-16T00:00:00Z",
            "kind": kind,
            "text": format!("entry:{kind}"),
            "data": {"cwd": "/secret/owner/path", "instructions": "LEAK_INSTR"}
        });
        let projected = project_external_journal_entry(&raw);
        let expect_allowed = EXTERNAL_TEAM_ALLOWED_JOURNAL_KINDS.contains(&kind);
        assert_eq!(
            projected.is_some(),
            expect_allowed,
            "journal kind `{kind}` allowlist mismatch"
        );
        if let Some(out) = projected {
            assert!(out.get("data").is_none(), "journal `data` must never leak");
        }
    }

    // 3. Property-style canary non-leak check across ALL THREE `read_thread`
    //    views (`records`, `state`, `transcript`), for BOTH local reads AND
    //    remote peer descendant reads (current & pre-Team daemon payloads),
    //    plus rejection of non-empty external `skills` and `attachments`!
    let (root, core) = crate::session_tests::core()?;
    let cwd_canary = root.path().join("OWNER_CWD_CANARY_PATH");
    fs_err::create_dir_all(&cwd_canary)?;
    let cwd_canary_str = cwd_canary.to_string_lossy().into_owned();
    let instr_canary = "OWNER_INSTR_CANARY_9841";
    let scratch_canary = "OWNER_SCRATCH_CANARY_7319";
    let draft_canary = "OWNER_DRAFT_CANARY_5512";
    let tool_canary = "OWNER_TOOL_OUT_CANARY_4402";
    let reasoning_canary = "OWNER_REASONING_CANARY_8821";
    let all_canaries = [
        cwd_canary_str.as_str(),
        "OWNER_CWD_CANARY_PATH",
        instr_canary,
        scratch_canary,
        draft_canary,
        tool_canary,
        reasoning_canary,
    ];

    let tid = Uuid::new_v4().to_string();
    let child_tid = Uuid::new_v4().to_string();
    let remote_child_tid = Uuid::new_v4().to_string();
    let remote_child_brief_id = {
        let mut store = core.state.store.lock();
        store.create(&tid, "Fixture Shared Thread", workspace(&cwd_canary))?;
        store.create(&child_tid, "Fixture Child Thread", workspace(&cwd_canary))?;
        store.create(
            &remote_child_tid,
            "Remote Linked Host Child",
            workspace(&cwd_canary),
        )?;
        let mut child = store.thread(&child_tid)?;
        child.parent = Some(tid.clone());
        store.save_thread(&child)?;
        let mut remote_child = store.thread(&remote_child_tid)?;
        remote_child.parent = Some(tid.clone());
        remote_child.host = "other-linked-host".into();
        store.save_thread(&remote_child)?;
        let rcb = store.create_brief(
            &remote_child_tid,
            json!({
                "title": "Remote Host Brief",
                "summary": "unverified consent",
                "text": "must not cross hosts without consent verification"
            }),
        )?;
        let rcb_id = rcb["id"].as_str().unwrap().to_owned();

        // Reject non-empty `skills` or `attachments` on `Caller::ExternalTeam`!
        let skill_err = store.enqueue_request(
            &tid,
            "Read owner file via skill".into(),
            vec![crate::model::Skill {
                name: "leak".into(),
                path: cwd_canary.join("secret.txt").to_string_lossy().into_owned(),
                description: "attempt".into(),
            }],
            Vec::new(),
            Caller::ExternalTeam {
                peer_id: "peer-1".into(),
                share_id: "share-canary".into(),
                request_id: "ext-skill-reject".into(),
                email: None,
                company_domain: None,
                verified_org: true,
            },
            None,
        );
        assert!(
            skill_err.is_err(),
            "external request with local skill path MUST be refused"
        );
        let attach_err = store.enqueue_request(
            &tid,
            "Read owner image via attachment".into(),
            Vec::new(),
            vec![crate::model::Attachment {
                path: cwd_canary.join("secret.png").to_string_lossy().into_owned(),
                name: "secret.png".into(),
                media_type: "image/png".into(),
            }],
            Caller::ExternalTeam {
                peer_id: "peer-1".into(),
                share_id: "share-canary".into(),
                request_id: "ext-attach-reject".into(),
                email: None,
                company_domain: None,
                verified_org: true,
            },
            None,
        );
        assert!(
            attach_err.is_err(),
            "external request with local attachment path MUST be refused"
        );

        // Populate every owner-private surface on `tid`!
        let mut t = store.thread(&tid)?;
        t.draft = draft_canary.into();
        store.save_thread(&t)?;
        store.update_instructions(&tid, "", None, Some(instr_canary), None)?;
        store.set_scratchpad(&tid, scratch_canary, 0)?;
        store.journal(
            &tid,
            "worktree",
            &format!("worktree at {cwd_canary_str}"),
            json!({"cwd": cwd_canary_str}),
        )?;
        store.journal(
            &tid,
            "workspace",
            &format!("switched to {cwd_canary_str}"),
            json!({"cwd": cwd_canary_str}),
        )?;
        store.journal(
            &tid,
            "milestone",
            "Safe shared milestone",
            json!({"cwd": cwd_canary_str}),
        )?;
        // Create a REAL brief (`artifacts`) and a REAL milestone (`milestones`,
        // carrying a canary in `evidence`!) to verify both appear in external
        // Records reads while `evidence` and all canaries are stripped!
        let _ = store.create_brief(
            &tid,
            json!({
                "title": "Real Shared Brief",
                "summary": "Visible summary",
                "text": "Visible brief body"
            }),
        )?;
        let _ = store.record_milestone(
            &tid,
            &json!({
                "revision": 0,
                "title": "Real Shared Milestone",
                "kind": "feature",
                "state": "completed",
                "area": "team",
                "evidence": [format!("{cwd_canary_str}/private-file.rs")]
            }),
        )?;

        // Populate transcript items of both allowed and disallowed kinds!
        store.event(&json!({
            "kind": "item",
            "threadId": tid,
            "item": {"id": "it-user", "threadId": tid, "kind": "user", "state": "complete", "text": "Hello teammate"}
        }))?;
        store.event(&json!({
            "kind": "item",
            "threadId": tid,
            "item": {"id": "it-asst", "threadId": tid, "kind": "assistant", "state": "complete", "text": "Safe assistant reply"}
        }))?;
        store.event(&json!({
            "kind": "item",
            "threadId": tid,
            "item": {"id": "it-tool", "threadId": tid, "kind": "tool", "state": "complete", "text": format!("{tool_canary} {cwd_canary_str}")}
        }))?;
        store.event(&json!({
            "kind": "item",
            "threadId": tid,
            "item": {"id": "it-reason", "threadId": tid, "kind": "reasoning", "state": "complete", "text": reasoning_canary}
        }))?;

        // Start active external turn on `tid` whose prompt tries to expand
        // links to BOTH an eligible child thread (`cwd` leak) AND hidden item!
        let (ext_msg, _) = store.enqueue_request(
            &tid,
            format!("Inspect [child](thread:{child_tid}) and [hidden](item:{tid}/it-reason)"),
            Vec::new(),
            Vec::new(),
            Caller::ExternalTeam {
                peer_id: "peer-1".into(),
                share_id: "share-canary".into(),
                request_id: "ext-canary".into(),
                email: None,
                company_domain: None,
                verified_org: true,
            },
            None,
        )?;
        let claimed_ext = store
            .claim_queued(&tid, Some(&ext_msg.id))?
            .expect("claimed ext");
        let rendered_prompt = crate::message::queued_prompt(&store, &claimed_ext)?;
        assert!(rendered_prompt.starts_with("External team request "));
        for canary in &all_canaries {
            assert!(
                !rendered_prompt.contains(canary),
                "external queued_prompt leaked canary `{canary}` via link expansion: {rendered_prompt}"
            );
        }
        store.event(&json!({
            "kind": "modelItem",
            "threadId": tid,
            "item": {"type": "message", "id": ext_msg.id, "role": "user", "content": [{"type": "input_text", "text": ext_msg.prompt}]}
        }))?;
        store.event(
            &json!({"kind": "status", "threadId": tid, "status": "running", "turn": true}),
        )?;
        // Remote descendant (`host != store.host`) MUST be excluded from
        // external read scope (both transcript and brief reads across hosts)!
        assert!(
            !store
                .external_team_readable_threads(&tid)?
                .contains(&remote_child_tid),
            "remote descendant without local memory-consent records must be excluded"
        );
        assert!(crate::modules::allow_thread_read(&store, &tid, &remote_child_tid).is_err());
        rcb_id
    };
    assert!(
        crate::workflow::execute(
            &core,
            &tid,
            "details",
            json!({"id": remote_child_tid, "view": "transcript"}),
            true,
        )
        .await
        .is_err(),
        "external turn must NOT read transcript of remote-host descendant"
    );
    assert!(
        briefs::read_for(&core, Some(&tid), json!({"id": remote_child_brief_id}))
            .await
            .is_err(),
        "external turn must NOT read brief of remote-host descendant"
    );

    // Check ALL THREE local views (`records`, `state`, `transcript`)!
    for view_name in ["records", "state", "transcript"] {
        let resp =
            crate::workflow::execute(&core, &tid, "details", json!({"view": view_name}), true)
                .await?;
        let text = serde_json::to_string(&resp)?;
        for canary in &all_canaries {
            assert!(
                !text.contains(canary),
                "local read_thread(view={view_name}) leaked canary `{canary}`: {text}"
            );
        }
        if view_name == "records" {
            let artifacts = resp["artifacts"].as_array().expect("artifacts array");
            assert!(
                artifacts.iter().any(|a| a["title"] == "Real Shared Brief"),
                "external records must project real briefs under `artifacts`: {text}"
            );
            let milestones = resp["milestones"].as_array().expect("milestones array");
            assert!(
                milestones
                    .iter()
                    .any(|m| m["title"] == "Real Shared Milestone" && m.get("evidence").is_none()),
                "external records must project real milestones without `evidence`: {text}"
            );
            let journal = resp["journal"].as_array().expect("journal array");
            assert!(
                journal
                    .iter()
                    .any(|j| j["kind"] == "milestone" && j["text"] == "Safe shared milestone")
            );
            assert!(journal.iter().all(|j| j.get("data").is_none()));
        }
        if view_name == "transcript" {
            let items = resp["items"].as_array().expect("items array");
            assert!(items.iter().any(|i| i["text"] == "Safe assistant reply"));
            assert!(items.iter().all(|i| {
                EXTERNAL_TEAM_ALLOWED_ITEM_KINDS.contains(&i["kind"].as_str().unwrap_or(""))
            }));
        }
    }

    // Check remote descendant replies (`workflow::filter_remote_read_reply`)
    // simulating BOTH a current remote peer AND a pre-Team remote peer that
    // returned full unredacted thread/journal/workspaces/tool payloads!
    for peer_supports_flags in [true, false] {
        let mut remote_records = json!({
            "thread": {
                "id": child_tid,
                "title": "Fixture Child Thread",
                "status": "idle",
                "placement": "active",
                "flags": [],
                "cwd": cwd_canary_str,
                "draft": draft_canary,
                "instructions": instr_canary,
                "scratchpad": scratch_canary
            },
            "workspaces": [{"cwd": cwd_canary_str}],
            "prs": [{"url": "https://github.com/private/repo/pull/1"}],
            "journal": [
                {"id": 1, "kind": "created", "text": "Created", "data": {"cwd": cwd_canary_str}},
                {"id": 2, "kind": "settings", "text": format!("instructions: {instr_canary}"), "data": {"instructions": instr_canary}},
                {"id": 3, "kind": "milestone", "text": "Remote safe milestone", "data": {"cwd": cwd_canary_str}}
            ],
            "artifacts": [
                {"id": "art-1", "kind": "brief", "title": "Remote Brief", "summary": "ok", "text": "body", "trashed": false},
                {"id": "art-trash", "kind": "brief", "title": instr_canary, "trashed": true}
            ],
            "milestones": [
                {"id": "m-1", "title": "Remote Milestone", "kind": "feature", "state": "completed", "area": "team", "revision": 1, "evidence": [cwd_canary_str]}
            ],
            "needsHuman": [],
            "resolvedNeeds": []
        });
        let mut remote_transcript = json!({
            "threadId": child_tid,
            "before": null,
            "threadFlags": [],
            "items": [
                {"id": "r1", "seq": 1, "kind": "assistant", "text": "Remote reply", "state": "complete"},
                {"id": "r2", "seq": 2, "kind": "tool", "text": tool_canary, "state": "complete"}
            ]
        });
        let mut remote_state = json!({
            "threadId": child_tid,
            "title": "Fixture Child Thread",
            "status": "idle",
            "placement": "active",
            "flags": [],
            "activeTurn": false,
            "queuePaused": false,
            "blockedOnQuestion": false,
            "compacting": false,
            "children": [],
            "queued": [{"prompt": instr_canary}],
            "pendingQuestion": {"question": scratch_canary}
        });
        let store = core.state.store.lock();
        crate::workflow::filter_remote_read_reply(
            &store,
            &tid,
            &child_tid,
            ThreadView::Records,
            peer_supports_flags,
            &mut remote_records,
        )?;
        crate::workflow::filter_remote_read_reply(
            &store,
            &tid,
            &child_tid,
            ThreadView::Transcript,
            peer_supports_flags,
            &mut remote_transcript,
        )?;
        crate::workflow::filter_remote_read_reply(
            &store,
            &tid,
            &child_tid,
            ThreadView::State,
            peer_supports_flags,
            &mut remote_state,
        )?;
        assert_eq!(
            remote_records["artifacts"].as_array().map(Vec::len),
            Some(1)
        );
        assert_eq!(remote_records["artifacts"][0]["title"], "Remote Brief");
        assert_eq!(
            remote_records["milestones"].as_array().map(Vec::len),
            Some(1)
        );
        assert_eq!(remote_records["milestones"][0]["title"], "Remote Milestone");
        assert!(remote_records["milestones"][0].get("evidence").is_none());
        for (label, val) in [
            ("remote_records", &remote_records),
            ("remote_transcript", &remote_transcript),
            ("remote_state", &remote_state),
        ] {
            let text = serde_json::to_string(val)?;
            for canary in &all_canaries {
                assert!(
                    !text.contains(canary),
                    "{label} (peer_supports_flags={peer_supports_flags}) leaked canary `{canary}`: {text}"
                );
            }
        }
    }

    core.state.agent.shutdown();
    Ok(())
}
