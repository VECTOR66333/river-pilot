//! `team_share` agent tool, human-only approval gate, and `warp` / `delegate` widening gate.

use std::{collections::BTreeSet, path::Path};

use anyhow::{Context, Result, bail, ensure};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;

use super::{rpcs::*, *};
use crate::{action::Actor, app::Core, model::*, plans::DelegatePlan, store::Store};

pub const HUMAN_ONLY_APPROVAL_PREFIX: &str = "team-share-human-only:";
pub fn is_human_only_approval_id(req_id: &str) -> bool {
    let tail = req_id.split_once(':').map_or(req_id, |(_, r)| r);
    req_id.starts_with(HUMAN_ONLY_APPROVAL_PREFIX) || tail.starts_with(HUMAN_ONLY_APPROVAL_PREFIX)
}
type IdSet = BTreeSet<String>;
type AuthRes = Result<WarpWriteAuth>;
type WAuth = WarpWriteAuth;
type WTarget<'a> = WarpWriteTarget<'a>;
type OptV<'a> = Option<&'a Value>;
pub(crate) type WarpGate<'a> = (&'a WarpWriteAuth, &'a ShareMutationGuard);
const DRIFT: &str = "Warp sharing exposure changed before commit; fresh human approval is required";
const MOVE_SH: &str = "Only the human user can move into a shared warp";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct WarpWriteAuth(AuthKind);
#[derive(Clone, Debug, PartialEq, Eq)]
enum AuthKind {
    HumanDirect,
    HumanApproved(String, String, i64, IdSet),
    NewUnsharedWarp,
    UnsharedOnly,
}
pub(crate) enum WarpWriteTarget<'a> {
    Move(&'a str),
    Create(&'a IdSet),
    Delegate(&'a str, bool),
}
impl WarpWriteAuth {
    pub(crate) fn for_actor(c: &Core, st: &Store, a: &Actor) -> Self {
        let ok = allow_human_in(c, Some(st), a);
        Self(if ok {
            AuthKind::HumanDirect
        } else {
            AuthKind::UnsharedOnly
        })
    }
    pub(crate) fn new_unshared_warp() -> Self {
        Self(AuthKind::NewUnsharedWarp)
    }
    pub(crate) fn unshared_only() -> Self {
        Self(AuthKind::UnsharedOnly)
    }
    fn approved(w: String, s: &TeamShare, ids: IdSet) -> Self {
        Self(AuthKind::HumanApproved(w, s.id.clone(), s.version, ids))
    }
}
#[cfg(any(test, feature = "test-support"))]
pub(crate) fn test_gate() -> (WarpWriteAuth, ShareMutationGuard) {
    (
        WarpWriteAuth(AuthKind::HumanDirect),
        test_guard_already_locked(),
    )
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, JsonSchema, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TeamShareOp {
    Share,
    Update,
    Revoke,
    PauseWrites,
    List,
}
#[derive(Clone, Copy, Debug, Deserialize, Serialize, JsonSchema, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TeamShareScope {
    All,
    Mine,
    Direct,
    Company,
}
#[derive(Clone, Debug, Deserialize, Serialize, JsonSchema)]
pub struct TeamShareArgs {
    pub op: TeamShareOp,
    pub id: Option<String>,
    pub target_kind: Option<ShareTargetKind>,
    pub target_id: Option<String>,
    pub audience_kind: Option<AudienceKind>,
    pub permission: Option<SharePermission>,
    pub acl: Option<Vec<AclRecipient>>,
    pub host_ids: Option<Vec<String>>,
    #[serde(alias = "writes_paused")]
    pub paused: Option<bool>,
    /// `list`: case-insensitive substring filter on share ID, target ID, title, or summary.
    pub query: Option<String>,
    /// `list`: owner filter (`"me"`, local host ID, or teammate owner substring).
    pub owner: Option<String>,
    /// `list`: scope filter (`all`, `mine`, `direct`, or `company`).
    pub scope: Option<TeamShareScope>,
    /// `list`: max shares to return (default 50, clamped to 1..=200).
    pub limit: Option<usize>,
}

pub fn requires_widening_approval(prev: Option<&TeamShare>, up: &UpsertShareInput) -> bool {
    use SharePermission::Write;
    let Some(o) = prev else {
        return true;
    };
    let aud = up.audience_kind != o.audience_kind;
    let new_a = up.acl.iter().any(|e| !o.acl.contains(e));
    let new_h = up.host_ids.iter().any(|h| !o.host_ids.contains(h));
    let unp = o.writes_paused && !up.writes_paused;
    let to_write = up.permission == Write && (o.permission != Write || unp);
    aud || new_a || new_h || to_write
}
fn share_prompt_summary(tk: ShareTargetKind, title: &str, up: &UpsertShareInput) -> String {
    let kind = if tk == ShareTargetKind::Warp {
        "warp"
    } else {
        "thread"
    };
    let perm = if up.permission == SharePermission::Write {
        "read/write"
    } else {
        "read-only"
    };
    let who = match up.audience_kind {
        AudienceKind::Org => "everyone in your organization (Company)".to_owned(),
        AudienceKind::Emails | AudienceKind::Peers => {
            let list = up
                .acl
                .iter()
                .map(|e| e.id.as_str())
                .collect::<Vec<_>>()
                .join(", ");
            if list.is_empty() {
                "(none)".to_owned()
            } else {
                list
            }
        }
    };
    format!(
        "{}: Share {kind} \"{title}\" ({}) with {who} ({perm})?",
        crate::tools::TEAM_SHARE,
        up.target_id
    )
}
async fn ask_human(c: &Core, thread: &str, tool: &str, body: Value) -> Result<()> {
    let id = format!("{HUMAN_ONLY_APPROVAL_PREFIX}{}", Uuid::new_v4());
    let p = serde_json::to_string_pretty(&body).unwrap_or_default();
    let (ag, r) = (&c.state.agent, Some(ApprovalRule::Share));
    let ok = ag.approval(c, thread, &id, format!("{tool}\n{p}"), r).await;
    ensure!(ok, "Team sharing widening declined");
    Ok(())
}
fn is_shared(c: &Core) -> bool {
    c.state.config.lock().shared_daemon.enabled || c.state.peers.is_shared()
}
pub(crate) fn tool_available(c: &Core) -> bool {
    sharing_on(c) && !is_shared(c)
}
fn req_share(c: &Core, raw: Option<&str>) -> Result<TeamShare> {
    let id = non_empty(raw.context("id")?, "id")?;
    let s = ro(c, |d| d.get_share(id))?.flatten();
    s.context("Team share not found")
}
fn check_access(st: &Store, who: &str, s: &TeamShare) -> Result<()> {
    let th = s.target_kind == ShareTargetKind::Thread;
    let allow = crate::modules::readable_threads(st, who)?;
    let ok = allow.is_none_or(|a| th && a.contains(&s.target_id));
    ensure!(ok, "Restricted sessions cannot manage this share");
    if th && st.find_thread(&s.target_id)?.is_some() {
        crate::modules::allow_thread_read(st, who, &s.target_id)?;
    }
    Ok(())
}

async fn upsert_tool(c: &Core, thread: &str, a: TeamShareArgs) -> Result<Value> {
    use {AudienceKind::Org, SharePermission::*};
    ensure!(sharing_on(c), "Team sharing is turned off");
    let (r, upd) = (&c.state.reader, a.op == TeamShareOp::Update);
    let mut prev = upd.then(|| req_share(c, a.id.as_deref())).transpose()?;
    let (tk, raw) = match &prev {
        Some(s) => (s.target_kind, s.target_id.clone()),
        None => (
            a.target_kind.context("target_kind")?,
            a.target_id.context("target_id")?,
        ),
    };
    let ip = a.permission.unwrap_or(Read);
    let (cid, title) = validate_target(&r.lock(), Some(thread), (tk, &raw, ip, upd))?;
    if prev.is_none() {
        prev = ro(c, |d| d.get_share_by_target(tk, &cid))?.flatten();
    }
    let p = prev.as_ref();
    let perm = a.permission.or(p.map(|s| s.permission)).unwrap_or(Read);
    if a.permission.is_none() && perm == Write {
        validate_target(&r.lock(), Some(thread), (tk, &cid, perm, true))?;
    }
    let pa = p.map(|s| s.audience_kind);
    let aud = a.audience_kind.or(pa).context("audience_kind")?;
    let mut acl = a.acl.unwrap_or_else(|| p.map_or(vec![], |s| s.acl.clone()));
    if aud == Org {
        acl.clear();
    }
    let hs = p.map_or(vec![], |s| s.host_ids.clone());
    let mut host_ids = a.host_ids.unwrap_or(hs);
    if host_ids.is_empty() {
        host_ids.push(c.state.host.clone());
    }
    let host_ids = super::db::normalize_host_ids(host_ids)?;
    let up = UpsertShareInput {
        id: p.map(|s| s.id.clone()),
        target_kind: tk,
        target_id: cid,
        audience_kind: aud,
        permission: perm,
        writes_paused: a.paused.or(p.map(|s| s.writes_paused)).unwrap_or(false),
        host_ids,
        acl,
    };
    if requires_widening_approval(p, &up) {
        let op = if upd { "update" } else { "share" };
        let summary = share_prompt_summary(tk, &title, &up);
        let b = json!({"op": op, "targetKind": tk, "targetId": up.target_id, "targetTitle": title, "audienceKind": aud, "permission": perm, "writesPaused": up.writes_paused, "hostIds": up.host_ids, "acl": up.acl});
        ask_human(c, thread, &summary, b).await?;
    }
    let exp = p.map(|s| (s.id.clone(), s.version));
    let out = upsert_live(c, Some(thread), up, Some(exp.as_ref())).await?;
    Ok(share_out(out))
}

pub(crate) async fn execute_tool(c: &Core, thread: &str, input: Value) -> Result<Value> {
    use TeamShareOp::*;
    let r = &c.state.reader;
    let ext = r.lock().is_running_external_team_turn(thread)?;
    ensure!(!ext, "External turns cannot manage shares");
    let sh = is_shared(c);
    ensure!(!sh, "Team sharing is unavailable on a shared daemon");
    let a: TeamShareArgs = serde_json::from_value(input).context("Invalid team_share args")?;
    match a.op {
        Share | Update => upsert_tool(c, thread, a).await,
        List => list_tool(c, thread, a).await,
        Revoke => {
            let id = non_empty(a.id.as_deref().context("id")?, "id")?;
            if let Some(s) = ro(c, |d| d.get_share(id))?.flatten() {
                check_access(&r.lock(), thread, &s)?;
            }
            let (revoked, ver) = revoke_live(c, id).await?;
            Ok(json!({"revoked": revoked, "shareSetVersion": ver}))
        }
        PauseWrites => {
            let (paused, ex) = (a.paused.context("paused")?, req_share(c, a.id.as_deref())?);
            check_access(&r.lock(), thread, &ex)?;
            if !paused && ex.permission == SharePermission::Write && ex.writes_paused {
                let b = json!({"op": "pause_writes", "id": ex.id, "targetId": ex.target_id, "writesPaused": false});
                ask_human(c, thread, crate::tools::TEAM_SHARE, b).await?;
            }
            let exp = (!paused).then_some(ex.version);
            let out = pause_live(c, &ex.id, paused, exp).await?;
            Ok(share_out(out))
        }
    }
}

async fn list_tool(c: &Core, caller: &str, a: TeamShareArgs) -> Result<Value> {
    use {AudienceKind::*, ShareTargetKind as K, TeamShareScope::*};
    let q = a.query.unwrap_or_default().trim().to_ascii_lowercase();
    let ow = a.owner.unwrap_or_default().trim().to_ascii_lowercase();
    let (sc, cap) = (a.scope.unwrap_or(All), a.limit.unwrap_or(50).clamp(1, 200));
    let hit = |h: &[&str]| q.is_empty() || h.iter().any(|s| s.to_ascii_lowercase().contains(&q));
    let allowed = crate::modules::readable_threads(&c.state.reader.lock(), caller)?;
    let (mut shares, mut unreach, mut unreach_peers, mut truncated_warps) =
        (Vec::new(), Vec::new(), Vec::new(), false);
    let me = ow.is_empty() || ow == "me" || ow == c.state.host.to_ascii_lowercase();
    if matches!(sc, All | Mine) && me {
        let st = c.state.reader.lock();
        for s in ro(c, |d| d.list_shares())?.unwrap_or_default() {
            let (th, tid) = (s.target_kind == K::Thread, &s.target_id);
            if allowed.as_ref().is_some_and(|a| !th || !a.contains(tid)) {
                continue;
            }
            let t = if th {
                st.find_thread(tid)?.map(|t| t.title)
            } else {
                st.warp(tid).ok().map(|w| w.name)
            };
            if hit(&[&s.id, tid, t.as_deref().unwrap_or("")]) {
                shares.push(json!(s));
            }
        }
    }
    if allowed.is_none() && sc != Mine && ow != "me" && sharing_on(c) {
        for dir in directories().into_iter().filter(|d| d.is_available(c)) {
            let list = match dir.list_shares(c).await {
                Ok(l) => l,
                Err(e) => {
                    unreach.push(json!({"directoryId": dir.id(), "label": dir.label(), "error": e.to_string()}));
                    continue;
                }
            };
            let hosted_on = c.state.config.lock().team_sharing.hosted_directory_enabled;
            let ns = format!("dir:{}", dir.id());
            if hosted_on && !list.is_empty() {
                let exp = chrono::Utc::now()
                    .timestamp_millis()
                    .saturating_add(15 * 60 * 1000);
                let routes = list
                    .iter()
                    .map(|s| hosted_share_route(s, &ns, exp))
                    .collect();
                let _ = save_remote_routes(&c.state.root, &c.state.host, routes).await;
            }
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(15);
            let eligible: Vec<DirectoryShare> = list
                .into_iter()
                .filter(|s| {
                    let sc_ok = sc == All
                        || (sc == Company && s.audience_kind == Some(Org))
                        || (sc == Direct && matches!(s.audience_kind, Some(Emails | Peers)));
                    sc_ok && (ow.is_empty() || s.owner_id.to_ascii_lowercase().contains(&ow))
                })
                .collect();
            let tr = shared_transport(c);
            // Discover member/descendant threads for both Warp and Thread shares; prioritize
            // explicit query matches and rotate across calls using an independent cursor.
            let n = eligible.len();
            let rot = if hosted_on && n > 16 {
                (tr.next_hosted_share_cursor().saturating_mul(16)) % n
            } else {
                0
            };
            let mut keyed: Vec<(bool, usize, DirectoryShare)> = eligible
                .into_iter()
                .enumerate()
                .map(|(idx, s)| {
                    let sum = s.summary.as_deref().unwrap_or("");
                    let direct_hit = !q.is_empty()
                        && hit(&[&s.share_id, &s.target_id, &s.owner_id, &s.title, sum]);
                    let order = if n > 0 { (idx + n - rot) % n } else { 0 };
                    (!direct_hit, order, s)
                })
                .collect();
            keyed.sort_by_key(|(miss, order, _)| (*miss, *order));
            let to_dial = keyed.len().min(16);
            let mut dialed = 0usize;
            for (_, _, s) in keyed {
                let threads = if hosted_on {
                    let now = tokio::time::Instant::now();
                    if dialed >= 16 || now >= deadline {
                        truncated_warps = true;
                        Vec::new()
                    } else {
                        let left = (to_dial - dialed).max(1) as u32;
                        let rem = deadline.saturating_duration_since(now);
                        let slice = (rem / left)
                            .max(std::time::Duration::from_millis(750))
                            .min(std::time::Duration::from_secs(4))
                            .min(rem);
                        let share_deadline = now + slice;
                        dialed += 1;
                        match tr
                            .discover_hosted_share_threads(&s, &ns, share_deadline)
                            .await
                        {
                            Ok(disc) => {
                                truncated_warps |= disc.truncated;
                                for err in disc.errors {
                                    unreach_peers.push(json!({"ownerId": s.owner_id, "shareId": s.share_id, "error": err}));
                                }
                                disc.threads
                            }
                            Err(e) => {
                                truncated_warps = true;
                                unreach_peers.push(json!({"ownerId": s.owner_id, "shareId": s.share_id, "error": e.to_string()}));
                                Vec::new()
                            }
                        }
                    }
                } else {
                    Vec::new()
                };
                let sum = s.summary.as_deref().unwrap_or("");
                if hit(&[&s.share_id, &s.target_id, &s.owner_id, &s.title, sum])
                    || threads.iter().any(|t| hit(&[&t.id, &t.title]))
                {
                    shares.push(json!({"external": true, "framedListing": frame_share_listing_with_threads(&s, &threads)?}));
                }
            }
        }
        if matches!(sc, All | Direct)
            && TeamPeersConfig::has_any_peers_for_host(&c.state.root, &c.state.host)
                .unwrap_or(false)
        {
            match shared_transport(c).list_grants_across_peers().await {
                Ok(rep) => {
                    unreach_peers.extend(
                        rep.unreachable
                            .into_iter()
                            .map(|u| json!({"peerId": u.peer_id, "error": u.error})),
                    );
                    let empty = Vec::new();
                    for s in rep.grants {
                        let sc_ok = sc == All || sc == Direct;
                        let o_ok = ow.is_empty() || s.owner_id.to_ascii_lowercase().contains(&ow);
                        let threads = rep
                            .member_threads
                            .get(&(s.owner_id.clone(), s.share_id.clone()))
                            .unwrap_or(&empty);
                        let matched = hit(&[&s.share_id, &s.target_id, &s.owner_id, &s.title])
                            || threads.iter().any(|t| hit(&[&t.id, &t.title]));
                        if sc_ok && o_ok && matched {
                            let f = frame_share_listing_with_threads(&s, threads)?;
                            shares.push(json!({"external": true, "framedListing": f}));
                        }
                    }
                }
                Err(e) => unreach_peers.push(json!({"error": e.to_string()})),
            }
        }
    }
    let truncated = truncated_warps || shares.len() > cap;
    shares.truncate(cap);
    Ok(json!({
        "shares": shares,
        "unreachableDirectories": unreach,
        "unreachablePeers": unreach_peers,
        "truncated": truncated
    }))
}

fn wid_of(st: &Store, w: &str) -> String {
    st.resolve_warp(w).map_or_else(|_| w.to_owned(), |r| r.id)
}
fn warp_share_at(root: &Path, wid: &str) -> Result<Option<TeamShare>> {
    let db = TeamSharingDb::open_if_exists_read_only(root)?;
    let r = db.map(|d| d.get_share_by_target(ShareTargetKind::Warp, wid));
    Ok(r.transpose()?.flatten())
}
fn family_exposure(st: &Store, tid: &str, wid: &str) -> Result<(IdSet, Vec<Value>)> {
    let (mut ids, mut rows) = (IdSet::new(), Vec::new());
    for id in st.family(tid)? {
        let Some(m) = st.find_thread(&id)? else {
            continue;
        };
        let ok = m.warp.as_deref() != Some(wid) && st.owns(&m) && m.moved_to.is_none();
        if ok && preflight_share_thread_with_store(st, &m).is_ok() {
            ids.insert(m.id.clone());
            rows.push(json!({"id": m.id, "title": m.title}));
        }
    }
    Ok((ids, rows))
}
fn excl(host: &str, flags: &IdSet) -> bool {
    crate::artifact_shares::is_flags_blocked_for_sharing_for_host(Some(host), flags)
}
fn approval_thread(c: &Core, caller: &str, fallback: Option<&str>) -> Result<String> {
    let st = c.state.reader.lock();
    if st.find_thread(caller)?.is_some_and(|t| st.owns(&t)) {
        return Ok(caller.to_owned());
    }
    if let Some(id) = fallback
        && let Some(t) = st.find_thread(id)?
        && st.owns(&t)
        && st.writable(id).is_ok()
    {
        let idle = t.status == Status::Idle && !t.active_turn && !c.state.agent.is_busy(id);
        let msg = "Cannot prompt for team-sharing widening on a forwarded cross-host warp operation while target thread is busy; retry once idle or run on the owning host";
        ensure!(idle, "{msg}");
        return Ok(id.to_owned());
    }
    let msg = "Cannot prompt for team-sharing widening on a forwarded cross-host warp operation when the caller thread is owned by another host; run on the owning host";
    bail!("{msg}")
}
pub(crate) fn allow_human_in(c: &Core, st: Option<&Store>, actor: &Actor) -> bool {
    let (s, cap) = (&c.state, crate::link::TEAM_SHARING_HUMAN_APPROVAL);
    match actor {
        Actor::User | Actor::RemoteControl => !is_shared(c),
        Actor::Peer(h) => {
            let rem = match st {
                Some(st) => st.remembered_shared(h),
                None => s.reader.lock().remembered_shared(h),
            };
            let p = s.peers.get(h);
            let ok = p.is_some_and(|p| !p.is_shared() && p.runs(cap));
            !is_shared(c) && !rem.unwrap_or(true) && ok
        }
        _ => false,
    }
}
pub(crate) fn family_has_peer_owned(st: &Store, id: &str) -> Result<bool> {
    let is_p = |m: Thread| !st.owns(&m) || m.moved_to.is_some();
    for mid in st.family(id)? {
        if st.find_thread(&mid)?.is_some_and(is_p) {
            return Ok(true);
        }
    }
    Ok(false)
}
pub(crate) fn authorize_warp_write(
    st: &Store,
    g: WarpGate<'_>,
    t: WTarget<'_>,
    w: OptS<'_>,
) -> Result<()> {
    use {AuthKind::*, WarpWriteTarget::*};
    let (a, wid) = (&g.0.0, w.map(|w| wid_of(st, w)));
    if let Move(id) = &t
        && let Some(th) = st.find_thread(id)?
        && th.warp.as_deref() != wid.as_deref()
    {
        let bad = match a {
            UnsharedOnly | HumanApproved(..) => family_has_peer_owned(st, id)?,
            HumanDirect | NewUnsharedWarp => false,
        };
        let msg = "Only the human user can move a peer-owned thread across warps";
        ensure!(!bad, "{msg}");
    }
    let (Some(wid), false) = (wid, matches!(a, HumanDirect)) else {
        return Ok(());
    };
    let Some(cur) = warp_share_at(st.data_root(), &wid)? else {
        return Ok(());
    };
    let ap = match a {
        NewUnsharedWarp => bail!("{DRIFT}"),
        UnsharedOnly => None,
        HumanApproved(w, sid, ver, ids) => Some((w, sid, *ver, ids)),
        HumanDirect => unreachable!(),
    };
    let same = ap.is_some_and(|(w, sid, ver, _)| wid == *w && cur.id == *sid && cur.version == ver);
    match t {
        Move(id) => {
            let ids = family_exposure(st, id, &wid)?.0;
            let ok = ids.is_empty()
                || (same && ap.is_some_and(|(_, _, _, a)| ids.iter().all(|t| a.contains(t))));
            ensure!(ok, "{}", if ap.is_some() { DRIFT } else { MOVE_SH });
        }
        Create(f) => ensure!(excl(&st.host, f) || same, "{DRIFT}"),
        Delegate(src, nw) => {
            let f = crate::modules::inherited_thread_flags(&st.host, &st.thread(src)?);
            ensure!(!nw && (excl(&st.host, &f) || same), "{DRIFT}");
        }
    }
    Ok(())
}
async fn ask_warp(c: &Core, on: &str, s: &TeamShare, wid: &str, mut b: Value) -> Result<()> {
    let wn = {
        let r = c.state.reader.lock();
        r.warp(wid).map_or(String::new(), |w| w.name)
    };
    (b["shareId"], b["shareVersion"], b["warpId"], b["warpName"]) =
        (json!(s.id), json!(s.version), json!(wid), json!(wn));
    ask_human(c, on, "warp", b).await
}
pub(crate) async fn gate_warp_assign(c: &Core, who: &str, id: &str, w: &str) -> AuthRes {
    let wid = wid_of(&c.state.reader.lock(), w);
    let Some(s) = warp_share_at(&c.state.root, &wid)? else {
        return Ok(WAuth::unshared_only());
    };
    let (ids, rows) = family_exposure(&c.state.reader.lock(), id, &wid)?;
    if !ids.is_empty() {
        let on = approval_thread(c, who, Some(id))?;
        let mut b = json!({"op": "assign", "newlySharedThreads": rows});
        if on != who {
            b["callerThread"] = json!(who);
        }
        ask_warp(c, &on, &s, &wid, b).await?;
    }
    Ok(WAuth::approved(wid, &s, ids))
}
pub(crate) async fn gate_warp_spawn(
    c: &Core,
    w: &str,
    t: &str,
    p: &Thread,
    f: OptV<'_>,
) -> AuthRes {
    let mut flags = crate::modules::inherited_thread_flags(&c.state.host, p);
    if let Some(arr) = f.and_then(Value::as_array) {
        flags.extend(arr.iter().filter_map(Value::as_str).map(str::to_owned));
    }
    let w = wid_of(&c.state.reader.lock(), w);
    if let Some(s) = warp_share_at(&c.state.root, &w)?
        && !excl(&c.state.host, &flags)
    {
        let on = approval_thread(c, &p.id, None)?;
        ask_warp(c, &on, &s, &w, json!({"op": "spawn", "title": t})).await?;
        return Ok(WAuth::approved(w, &s, IdSet::new()));
    }
    Ok(WAuth::unshared_only())
}
pub(crate) async fn gate_delegate_plan(c: &Core, id: &str, r: &DelegatePlan) -> AuthRes {
    if r.prompt.trim().is_empty() {
        return Ok(WAuth::unshared_only());
    }
    let (rdr, src) = (&c.state.reader, c.state.reader.lock().thread(id)?);
    let Some(w) = src.warp.clone() else {
        return Ok(WAuth::new_unshared_warp());
    };
    let mut t = r.title.clone().unwrap_or_default();
    let f = crate::modules::inherited_thread_flags(&c.state.host, &src);
    if t.is_empty() && !excl(&c.state.host, &f) && warp_share_at(&c.state.root, &w)?.is_some() {
        let p = rdr.lock().reviewed_plan(id, &r.plan, r.revision)?;
        t = p["title"].as_str().unwrap_or("").into();
    }
    gate_warp_spawn(c, &w, &t, &src, None).await
}
