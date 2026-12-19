//! `Actor::User`-only session RPCs for team sharing.

use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use parking_lot::{Mutex, MutexGuard};
use river_pilot_net::{Close, CloseCode, EndpointId, SecretKey};
use serde_json::{Value, json};

use super::*;
use crate::action::{Action, Actor};
use crate::{app::Core, store::Store};

/// Serializes share DB writes against warp commits (`SHARE_MUTATION_LOCK -> store`).
pub(crate) static SHARE_MUTATION_LOCK: Mutex<()> = Mutex::new(());
pub(crate) struct ShareMutationGuard(#[allow(dead_code)] Option<MutexGuard<'static, ()>>);
pub(crate) fn lock_share_mutations() -> ShareMutationGuard {
    ShareMutationGuard(Some(SHARE_MUTATION_LOCK.lock()))
}
#[cfg(any(test, feature = "test-support"))]
pub(crate) fn test_guard_already_locked() -> ShareMutationGuard {
    ShareMutationGuard(None)
}
#[cfg(test)]
type Hook = (&'static str, String, Box<dyn FnOnce() + Send>);
#[cfg(test)]
pub(crate) static TEST_HOOKS: Mutex<Vec<Hook>> = Mutex::new(Vec::new());
#[cfg(test)]
pub(crate) fn test_hook(point: &str, key: &str) {
    let mut g = TEST_HOOKS.lock();
    let cb = g
        .iter()
        .position(|h| h.0 == point && h.1 == key)
        .map(|i| g.remove(i).2);
    drop(g);
    if let Some(f) = cb {
        f();
    }
}

pub const METHODS: &[&str] = &[
    "team.shares.list",
    "team.share.upsert",
    "team.share.revoke",
    "team.share.pause_writes",
    "team.thread.set_local_only",
];
pub const PEER_METHODS: &[&str] = &[
    "team.peers.list",
    "team.peers.remove",
    "team.pair.start",
    "team.pair.pending",
    "team.pair.confirm",
    "team.pair.cancel",
    "team.pair.join",
    "team.metrics",
];
pub fn is_rpc_method(m: &str) -> bool {
    METHODS.contains(&m) || PEER_METHODS.contains(&m)
}
pub(crate) type Exp<'a> = Option<Option<&'a (String, i64)>>;
pub(crate) type OptS<'a> = Option<&'a str>;
type Target<'a> = (ShareTargetKind, &'a str, SharePermission, bool);
type ShareRes = Result<(TeamShare, i64)>;
type Up = UpsertShareInput;
type Rev = Result<RevokedExternalTurns>;
type MutOut<T> = Result<(T, i64, RevokedExternalTurns, bool)>;
pub(crate) const SHARE_REQ_SQL: &str = "SELECT thread_id,id FROM requests WHERE json_extract(body,'$.caller.kind')='external_team' AND json_extract(body,'$.state')!='completed' AND json_extract(body,'$.caller.shareId')=?1 UNION SELECT thread_id,id FROM requests WHERE json_extract(body,'$.externalTeamCaller') IS NOT NULL AND COALESCE(json_extract(body,'$.outcome'),'') NOT IN ('replied','retired') AND json_extract(body,'$.externalTeamCaller.shareId')=?1";
const PEER_REQ_SQL: &str = "SELECT thread_id,id FROM requests WHERE json_extract(body,'$.caller.kind')='external_team' AND json_extract(body,'$.state')!='completed' AND json_extract(body,'$.caller.peerId')=?1 UNION SELECT thread_id,id FROM requests WHERE json_extract(body,'$.externalTeamCaller') IS NOT NULL AND COALESCE(json_extract(body,'$.outcome'),'') NOT IN ('replied','retired') AND json_extract(body,'$.externalTeamCaller.peerId')=?1";

struct JoinLeaseDrop {
    lease: Option<super::peers_config::PairJoinGuard>,
    core: Core,
}
impl Drop for JoinLeaseDrop {
    fn drop(&mut self) {
        self.lease.take();
        crate::phones::configure(&self.core);
    }
}
fn hold_join_lease(core: &Core) -> JoinLeaseDrop {
    JoinLeaseDrop {
        lease: Some(shared_offers(&core.state.root).begin_join()),
        core: core.clone(),
    }
}

pub(crate) fn ro<T>(c: &Core, f: impl FnOnce(&TeamSharingDb) -> Result<T>) -> Result<Option<T>> {
    let db = TeamSharingDb::open_if_exists_read_only(&c.state.root)?;
    db.map(|d| f(&d)).transpose()
}
pub(crate) fn sharing_on(c: &Core) -> bool {
    c.state.config.lock().team_sharing.iroh_enabled != Some(false)
}
pub(crate) fn share_out((share, ver): (TeamShare, i64)) -> Value {
    json!({"share": share, "shareSetVersion": ver})
}
pub(crate) fn non_empty<'a>(s: &'a str, k: &str) -> Result<&'a str> {
    let s = s.trim();
    ensure!(!s.is_empty(), "{k} required");
    Ok(s)
}
pub(crate) fn validate_target(st: &Store, w: OptS<'_>, t: Target<'_>) -> Result<(String, String)> {
    let (k, id, p, exact) = (t.0, non_empty(t.1, "targetId")?, t.2, t.3);
    let allow = match w {
        Some(w) => crate::modules::readable_threads(st, w)?,
        None => None,
    };
    if k == ShareTargetKind::Warp {
        ensure!(allow.is_none(), "Restricted sessions cannot share warps");
        let w = if exact {
            st.warp(id)?
        } else {
            st.resolve_warp(id)?
        };
        ensure!(w.shared_host.is_none(), "Cannot share shared-host warp");
        return Ok((w.id, w.name));
    }
    let t = st.thread(id)?;
    ensure!(allow.is_none_or(|a| a.contains(&t.id)), "Thread not found");
    if let Some(w) = w {
        crate::modules::allow_thread_read(st, w, &t.id)?;
    }
    ensure!(st.owns(&t) && t.moved_to.is_none(), "Thread not owned here");
    preflight_share_thread_with_store(st, &t)?;
    let cap = t.delegate && p == SharePermission::Write;
    ensure!(!cap, "Delegate threads are read-only externally");
    Ok((t.id, t.title))
}
pub(crate) fn cancel_reqs(st: &mut Store, sid: &str, sh: Option<&TeamShare>) -> Rev {
    cancel_reqs_sql(st, SHARE_REQ_SQL, sid, sh)
}
fn cancel_peer_reqs(st: &mut Store, pid: &str) -> Rev {
    cancel_reqs_sql(st, PEER_REQ_SQL, pid, None)
}
fn cancel_reqs_sql(st: &mut Store, sql: &str, key: &str, sh: Option<&TeamShare>) -> Rev {
    let mut rev = RevokedExternalTurns::default();
    let pairs: Vec<(String, String)> = st
        .conn
        .prepare(sql)?
        .query_map([key], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (tid, rid) in pairs {
        let Some(m) = st.external_team_caller_for_request(&tid, &rid)? else {
            continue;
        };
        let th = st.find_thread(&tid)?;
        let ok = sh.is_some_and(|sh| {
            let id = ExternalCallerIdentity::from_stored_caller(&m.caller);
            let wr = sh.permission == SharePermission::Write && !sh.writes_paused;
            let ok_t = |t: &Thread| {
                !t.delegate
                    && st.owns(t)
                    && t.moved_to.is_none()
                    && share_covers_thread(sh, t)
                    && preflight_share_thread_with_store(st, t).is_ok()
            };
            wr && share_admits_caller(sh, &id) && th.as_ref().is_some_and(ok_t)
        });
        if m.outcome.as_deref() != Some("canceled") && ok {
            continue;
        }
        let cur = th.and_then(|t| t.request_id);
        let run = cur.as_deref() == Some(&rid) && st.is_running_external_team_turn(&tid)?;
        let _ = st.cancel_external_team_request_by_id(&tid, &rid)?;
        if !rev.affected_threads.contains(&tid) {
            rev.affected_threads.push(tid.clone());
        }
        if run {
            rev.running_external.push((tid, rid));
        }
    }
    Ok(rev)
}
async fn mutate<T>(c: &Core, f: impl FnOnce(&mut Store, bool) -> MutOut<T>) -> Result<(T, i64)> {
    let (val, ver, rev, emit) = {
        let (_g, on) = (lock_share_mutations(), sharing_on(c));
        f(&mut c.state.store.lock(), on)?
    };
    if emit {
        if !rev.is_empty() {
            finish_revoked_external_turns(c, &rev).await;
        }
        crate::phones::configure(c);
        let _ = c.emit(EVENT, json!({"shareSetVersion": ver}));
    }
    Ok((val, ver))
}
pub(crate) fn sync_share_fence(c: &Core) -> Result<()> {
    let (_g, mut st) = (lock_share_mutations(), c.state.store.lock());
    let on = ro(c, |d| d.has_any_shares())?.unwrap_or(false);
    set_fence_durable(&mut st, on)
}
pub(crate) async fn upsert_live(c: &Core, w: OptS<'_>, mut up: Up, exp: Exp<'_>) -> ShareRes {
    let exact = exp.is_some();
    let exp = exp.map(|o| o.map(|(id, v)| (id.as_str(), *v)));
    mutate(c, |st, on| {
        ensure!(on, "Team sharing is turned off");
        let tgt = (up.target_kind, up.target_id.as_str(), up.permission, exact);
        up.target_id = validate_target(st, w, tgt)?.0;
        if up.host_ids.is_empty() {
            up.host_ids.push(c.state.host.clone());
        }
        let mut db = TeamSharingDb::open(&c.state.root, &c.state.host)?;
        set_fence_durable(st, true)?;
        #[cfg(test)]
        test_hook("before_sidecar_upsert", &up.target_id);
        let s = db.upsert_if(up, exp).inspect_err(|_| {
            let _ = set_fence_durable(st, db.has_any_shares().unwrap_or(true));
        })?;
        let (ver, rev) = (db.share_set_version()?, cancel_reqs(st, &s.id, Some(&s))?);
        Ok((s, ver, rev, true))
    })
    .await
}
pub(crate) async fn revoke_live(c: &Core, sid: &str) -> Result<(Option<ShareRevocation>, i64)> {
    let sid = non_empty(sid, "id")?;
    mutate(c, |st, _| {
        let Some(mut db) = TeamSharingDb::open_if_exists(&c.state.root)? else {
            return Ok((None, 0, Default::default(), false));
        };
        let (r, ver) = (db.revoke_share(sid)?, db.share_set_version()?);
        #[cfg(test)]
        test_hook("before_fence_lower", sid);
        set_fence_durable(st, db.has_any_shares()?)?;
        let emit = r.is_some();
        let rev = if emit {
            cancel_reqs(st, sid, None)?
        } else {
            Default::default()
        };
        Ok((r, ver, rev, emit))
    })
    .await
}
pub(crate) async fn pause_live(c: &Core, sid: &str, paused: bool, exp: Option<i64>) -> ShareRes {
    let sid = non_empty(sid, "id")?;
    mutate(c, |st, on| {
        ensure!(paused || on, "Team sharing is turned off");
        let mut db = TeamSharingDb::open_if_exists(&c.state.root)?.context("Share not found")?;
        let s = db.pause_if(sid, paused, exp)?.context("Share not found")?;
        let ver = db.share_set_version()?;
        let rev = cancel_reqs(st, sid, on.then_some(&s))?;
        Ok((s, ver, rev, true))
    })
    .await
}
pub(crate) async fn handle(c: &Core, a: &Actor, sh: bool, m: &str, p: Value) -> Result<Value> {
    ensure!(*a == Actor::User, "Only the local user may manage sharing");
    let blk = sh || c.state.config.lock().shared_daemon.enabled || c.state.peers.is_shared();
    ensure!(!blk, "Team sharing is unavailable on a shared daemon");
    let str_p = |k| p[k].as_str().context(k);
    match m {
        "team.shares.list" => {
            let cfg = c.state.config.lock().team_sharing;
            let f = |d: &TeamSharingDb| {
                let (s, v) = (d.list_shares()?, d.share_set_version()?);
                Ok((s, v, d.applied_version()?))
            };
            let (s, v, a) = ro(c, f)?.unwrap_or_default();
            Ok(json!({"shareSetVersion": v, "appliedVersion": a, "shares": s, "config": cfg}))
        }
        "team.share.upsert" => {
            let up = serde_json::from_value(p)?;
            Ok(share_out(upsert_live(c, None, up, None).await?))
        }
        "team.share.revoke" => {
            let (r, v) = revoke_live(c, str_p("id")?).await?;
            Ok(json!({"revoked": r, "shareSetVersion": v}))
        }
        "team.share.pause_writes" => {
            let (id, paused) = (str_p("id")?, p["paused"].as_bool().context("paused")?);
            Ok(share_out(pause_live(c, id, paused, None).await?))
        }
        "team.thread.set_local_only" => {
            let id = str_p("threadId")?.to_owned();
            let enabled = p["localOnly"].as_bool().context("localOnly")?;
            let owner = {
                let st = c.state.store.lock();
                let t = st.thread(&id)?;
                let owns = st.owns(&t);
                (!owns).then_some(t.host).or(t.moved_to.map(|m| m.host))
            };
            if let Some(h) = owner {
                bail!("Thread {id} is owned by {h}; change local-only there");
            }
            let flag = LOCAL_ONLY_FLAG.into();
            let act = Action::SetFlag { id, flag, enabled };
            let out = Box::pin(crate::action::dispatch(c, Actor::User, act)).await?;
            if enabled && let Some(v) = ro(c, |d| d.share_set_version())? {
                let _ = c.emit(EVENT, json!({"shareSetVersion": v}));
            }
            Ok(out)
        }
        "team.metrics" => Ok(json!({
            "metrics": shared_metrics(&c.state.root).snapshot(),
        })),
        "team.peers.list" => {
            let now = chrono::Utc::now().timestamp_millis();
            let peers = TeamPeersConfig::load_for_host(&c.state.root, &c.state.host)?.peers;
            let pending = shared_offers(&c.state.root).pending(now);
            let cfg = c.state.config.lock().team_sharing;
            Ok(json!({
                "peers": peers,
                "pendingAttempt": pending,
                "irohActive": team_iroh_wanted(c),
                "config": cfg,
                "metrics": shared_metrics(&c.state.root).snapshot(),
            }))
        }
        "team.peers.remove" => {
            let ep: EndpointId = non_empty(str_p("peerId")?, "peerId")?
                .parse()
                .context("Invalid peerId")?;
            let pid = ep.to_string();
            let (removed, rev, ver) = {
                let (_g, mut st) = (lock_share_mutations(), c.state.store.lock());
                let mut cfg = TeamPeersConfig::load_for_host(&c.state.root, &c.state.host)?;
                let removed = cfg.remove(&pid);
                if removed {
                    cfg.save(&c.state.root, &c.state.host)?;
                }
                let ver = if let Some(mut db) = TeamSharingDb::open_if_exists(&c.state.root)?
                    && db.remove_peer_acl_and_routes(&pid)?
                {
                    Some(db.share_set_version()?)
                } else {
                    None
                };
                let rev = cancel_peer_reqs(&mut st, &pid)?;
                let _ = st.cancel_external_team_requests_for_peer(&pid)?;
                (removed, rev, ver)
            };
            if !rev.is_empty() {
                finish_revoked_external_turns(c, &rev).await;
            }
            shared_lines(&c.state.root).revoke(
                &ep,
                &Close::new(CloseCode::TEAM_REVOKED, "Teammate removed"),
            );
            evict_peer_in_all_transports(&c.state.root, &ep);
            crate::phones::configure(c);
            if let Some(v) = ver {
                let _ = c.emit(EVENT, json!({"shareSetVersion": v}));
            }
            Ok(json!({"removed": removed, "peerId": pid}))
        }
        "team.pair.start" => {
            ensure!(sharing_on(c), "Team sharing is turned off");
            let _start_lease = hold_join_lease(c);
            crate::phones::configure(c);
            let (ep, relays, addrs) =
                match crate::phone_endpoint::wait_for_team_endpoint_info(Duration::from_secs(3))
                    .await
                {
                    Some(info) => info,
                    None => {
                        let key = crate::iroh_key::load_or_create(&c.state.root, &c.state.host)?;
                        (
                            SecretKey::from_bytes(key.bytes()).public(),
                            Vec::new(),
                            Vec::new(),
                        )
                    }
                };
            let now = chrono::Utc::now().timestamp_millis();
            let offer =
                shared_offers(&c.state.root).start_offer(ep, relays, addrs, now, PAIR_OFFER_TTL)?;
            let uri = build_pair_uri(&ep, &offer.code, &offer.relays, &offer.addrs);
            let core_exp = c.clone();
            tokio::spawn(async move {
                tokio::time::sleep(PAIR_OFFER_TTL + Duration::from_millis(50)).await;
                crate::phones::configure(&core_exp);
            });
            Ok(json!({"offer": offer, "uri": uri}))
        }
        "team.pair.pending" => {
            let now = chrono::Utc::now().timestamp_millis();
            Ok(json!({"pending": shared_offers(&c.state.root).pending(now)}))
        }
        "team.pair.confirm" => {
            let attempt = non_empty(str_p("attemptId")?, "attemptId")?;
            let allow = p["allow"].as_bool().context("allow")?;
            let local_name = p["name"].as_str().unwrap_or(&c.state.host);
            let now = chrono::Utc::now().timestamp_millis();
            let (ep, peer_name) =
                shared_offers(&c.state.root).confirm_attempt(attempt, allow, local_name, now)?;
            Ok(json!({"allowed": allow, "peerId": ep.to_string(), "peerName": peer_name}))
        }
        "team.pair.cancel" => {
            let canceled = shared_offers(&c.state.root).cancel_offer();
            crate::phones::configure(c);
            Ok(json!({"canceled": canceled}))
        }
        "team.pair.join" => {
            ensure!(sharing_on(c), "Team sharing is turned off");
            let (ep, code, relays, addrs) = if let Some(uri) = p["uri"].as_str() {
                let d = parse_pair_uri(uri)?;
                (d.endpoint_id, d.code, d.relays, d.addrs)
            } else {
                let svec = |k: &str| {
                    p[k].as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|v| v.as_str().map(str::to_owned))
                        .collect()
                };
                (
                    non_empty(str_p("endpointId")?, "endpointId")?
                        .parse()
                        .context("Invalid endpointId")?,
                    non_empty(str_p("code")?, "code")?.to_owned(),
                    svec("relays"),
                    svec("addrs"),
                )
            };
            let my_name = p["name"].as_str().unwrap_or(&c.state.host).to_owned();
            let _join_guard = hold_join_lease(c);
            crate::phones::configure(c);
            if crate::phone_endpoint::dialer_for_team().is_none() {
                let _ = crate::phone_endpoint::wait_for_team_dialer(Duration::from_secs(10)).await;
            }
            let (_, my_relays, my_addrs) =
                crate::phone_endpoint::team_endpoint_info().unwrap_or((ep, Vec::new(), Vec::new()));
            let peer = shared_transport(c)
                .dial_pair(ep, relays, addrs, code, my_name, my_relays, my_addrs)
                .await?;
            Ok(json!({"peer": peer}))
        }
        other => bail!("Unknown team-sharing RPC: {other}"),
    }
}
