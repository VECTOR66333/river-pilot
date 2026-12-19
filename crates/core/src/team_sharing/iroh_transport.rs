//! Outbound `river-pilot/team/1` client (`IrohTeamTransport`): 60-second idle-TTL
//! QUIC pool with atomic authorization/generation registration, sanitized transport
//! errors, `HelloAck` capability negotiation, deadline-bounded `ListGrants` +
//! `ListWarpThreads` fan-out with per-owner `oss:<peer_id>` route isolation and
//! truncated-discovery route preservation, brief-route caching, and
//! [`ExternalTeamTransport`].

use std::{
    collections::{HashMap, HashSet},
    net::SocketAddr,
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Weak,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail, ensure};
use futures_util::stream::{FuturesUnordered, StreamExt};
use parking_lot::Mutex;
use river_pilot_net::{
    Close, CloseCode, Dialer, EndpointAddr, EndpointId, RelayUrl, endpoint::STEP_DEADLINE,
    iroh::endpoint::Connection,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::{sync::Notify, time::timeout};

use super::{
    AudienceKind, DirectoryShare, ExternalBrief, ExternalContextKind, ExternalReadThreadResponse,
    ExternalTeamTransport, ExternalThreadSummary, RemoteRequestRoute, RemoteRoute, TEAM_ALPN,
    TEAM_WIRE_VERSION, TeamPeerRecord, TeamPeersConfig, TeamRequest, TeamResponse, TeamSharingDb,
    iroh_protocol::sharing_enabled,
    metrics::{TeamMetrics, inc, shared_metrics},
    peers_config::is_known_peer_in_memory,
    read_frame,
    routing::ExtFut,
    write_frame,
};
use crate::{app::Core, phone_endpoint::TeamDialLease, records::ThreadView};

pub const OUTBOUND_IDLE_TTL: Duration = Duration::from_secs(60);
const ROUTE_LEASE_MS: i64 = 15 * 60 * 1000;
const REQUEST_ROUTE_TTL_MS: i64 = 24 * 60 * 60 * 1000;
const MAX_GRANT_FANS: usize = 8;
const MAX_WARP_DISCOVERY_PER_PEER: usize = 32;
const WARP_DISCOVERY_DEADLINE: Duration = Duration::from_secs(15);
const LIST_GRANTS_DEADLINE: Duration = Duration::from_secs(20);
const NO_REPLY_ERR: &str =
    "Teammate's River Pilot version does not support team request replies yet";

type DialHook = Arc<dyn Fn() -> Option<Dialer> + Send + Sync>;
type LeaseHook = Arc<dyn Fn() -> Option<TeamDialLease> + Send + Sync>;
type AuthHook = Arc<dyn Fn(&EndpointId) -> bool + Send + Sync>;
type TransportMap = HashMap<(PathBuf, String), Arc<IrohTeamTransport>>;
static TRANSPORTS: LazyLock<Mutex<TransportMap>> = LazyLock::new(Default::default);

/// Per-owner OSS route namespace isolating each teammate's cached routes.
pub fn oss_namespace(peer_id: &str) -> String {
    format!("oss:{peer_id}")
}

/// Maps remote wire error codes strictly to fixed local strings so untrusted
/// peer-supplied error text can never prompt-inject a local agent.
pub fn map_remote_error(code: &str) -> &'static str {
    match code {
        "not_found" => "Shared item unavailable",
        "writes_paused" => "Writes are paused on this share",
        "permission_denied" => "Write permission denied",
        "version_stale" => "Share set version is stale",
        "team_off" => "Team sharing is off on teammate's host",
        "revoked" => "Teammate access revoked",
        "pair_denied" => "Pairing denied",
        "bad_request" | "bad_hello" | "unsupported_version" => "Invalid team protocol request",
        "busy" => "Teammate host is busy",
        _ => "Teammate request failed",
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UnreachablePeer {
    pub peer_id: String,
    pub name: String,
    pub error: String,
}

impl UnreachablePeer {
    fn from_peer(peer: &TeamPeerRecord, error: impl Into<String>) -> Self {
        Self {
            peer_id: peer.peer_id.clone(),
            name: peer.name.clone(),
            error: error.into(),
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct PeerGrantsReport {
    pub grants: Vec<DirectoryShare>,
    /// Discovered member/descendant threads keyed by `(owner_id, share_id)`.
    pub member_threads: HashMap<(String, String), Vec<ExternalThreadSummary>>,
    pub unreachable: Vec<UnreachablePeer>,
}

struct PooledConn {
    conn: Connection,
    last_used: Instant,
    supports_reply_delivery: bool,
}

#[derive(Default)]
struct PoolState {
    conns: HashMap<EndpointId, PooledConn>,
    peer_gen: HashMap<EndpointId, u64>,
    clear_gen: u64,
}

impl PoolState {
    fn token(&self, peer: &EndpointId) -> (u64, u64) {
        (
            self.clear_gen,
            self.peer_gen.get(peer).copied().unwrap_or(0),
        )
    }
}

pub struct IrohTeamTransport {
    weak: Weak<Self>,
    root: PathBuf,
    host_id: String,
    lease_fn: LeaseHook,
    auth_check: AuthHook,
    pool: Mutex<PoolState>,
    dialing: Mutex<HashMap<EndpointId, Arc<tokio::sync::Mutex<()>>>>,
    idle_ttl: Duration,
    metrics: Arc<TeamMetrics>,
    discovery_cursor: AtomicUsize,
    share_cursors: Mutex<HashMap<String, usize>>,
    reaper_wake: Arc<Notify>,
    reaper_started: AtomicBool,
}

fn build_addr(ep: EndpointId, relays: &[String], addrs: &[String]) -> EndpointAddr {
    let a = relays
        .iter()
        .filter_map(|r| r.parse::<RelayUrl>().ok())
        .fold(EndpointAddr::new(ep), EndpointAddr::with_relay_url);
    addrs
        .iter()
        .filter_map(|s| s.parse::<SocketAddr>().ok())
        .fold(a, EndpointAddr::with_ip_addr)
}

fn resp_err(resp: TeamResponse, op: &str) -> anyhow::Error {
    match resp {
        TeamResponse::Error { code, .. } => anyhow!("{}", map_remote_error(&code)),
        _ => anyhow!("Unexpected {op} response"),
    }
}

async fn exchange(conn: &Connection, req: &TeamRequest) -> Result<TeamResponse> {
    let (mut s, mut r) = match timeout(STEP_DEADLINE, conn.open_bi()).await {
        Ok(Ok(pair)) => pair,
        Ok(Err(_)) => bail!("Teammate connection failed"),
        Err(_) => bail!("Teammate stream timed out"),
    };
    if write_frame(&mut s, req).await.is_err() {
        bail!("Teammate write failed");
    }
    read_frame(&mut r)
        .await
        .map_err(|_| anyhow!("Invalid team protocol response"))
}

async fn exchange_with_lease(
    conn: &Connection,
    req: &TeamRequest,
    lease: &mut TeamDialLease,
) -> Result<TeamResponse> {
    tokio::select! {
        biased;
        () = lease.wait_shutdown() => bail!("Team Iroh endpoint shutting down"),
        res = exchange(conn, req) => res,
    }
}

fn default_auth_check(root: PathBuf, host_id: String) -> AuthHook {
    Arc::new(move |id| is_known_peer_in_memory(&root, &host_id, id))
}

impl IrohTeamTransport {
    pub fn new(root: PathBuf, host_id: String, dialer_fn: DialHook) -> Arc<Self> {
        Self::with_idle_ttl(root, host_id, dialer_fn, OUTBOUND_IDLE_TTL)
    }

    pub fn with_idle_ttl(
        root: PathBuf,
        host_id: String,
        dialer_fn: DialHook,
        idle_ttl: Duration,
    ) -> Arc<Self> {
        let auth = default_auth_check(root.clone(), host_id.clone());
        let lease_fn: LeaseHook = Arc::new(move || dialer_fn().map(TeamDialLease::standalone));
        Self::with_lease_options(root, host_id, lease_fn, auth, idle_ttl)
    }

    fn with_lease_options(
        root: PathBuf,
        host_id: String,
        lease_fn: LeaseHook,
        auth_check: AuthHook,
        idle_ttl: Duration,
    ) -> Arc<Self> {
        let metrics = shared_metrics(&root);
        Arc::new_cyclic(|weak| Self {
            weak: weak.clone(),
            root,
            host_id,
            lease_fn,
            auth_check,
            pool: Mutex::default(),
            dialing: Mutex::default(),
            idle_ttl,
            metrics,
            discovery_cursor: AtomicUsize::new(0),
            share_cursors: Mutex::default(),
            reaper_wake: Arc::new(Notify::new()),
            reaper_started: AtomicBool::new(false),
        })
    }

    pub fn for_daemon(c: &Core) -> Arc<Self> {
        let core = c.clone();
        let auth: AuthHook = Arc::new(move |id| {
            sharing_enabled(&core)
                && is_known_peer_in_memory(&core.state.root, &core.state.host, id)
        });
        Self::with_lease_options(
            c.state.root.clone(),
            c.state.host.clone(),
            Arc::new(crate::phone_endpoint::dialer_for_team),
            auth,
            OUTBOUND_IDLE_TTL,
        )
    }

    pub fn pooled_count(&self) -> usize {
        self.pool.lock().conns.len()
    }

    fn close_evicted(&self, conn: &Connection, code: CloseCode, reason: &'static str) {
        inc(&self.metrics.outbound_pool_evictions);
        Close::new(code, reason).apply(conn);
    }

    pub fn evict(&self, peer: &EndpointId) {
        let removed = {
            let mut g = self.pool.lock();
            let v = g.peer_gen.entry(*peer).or_insert(0);
            *v = v.wrapping_add(1);
            g.conns.remove(peer)
        };
        if let Some(e) = removed {
            self.close_evicted(&e.conn, CloseCode::TEAM_REVOKED, "Peer removed");
        }
    }

    pub(crate) fn evict_if_same(&self, peer: &EndpointId, failed: &Connection) {
        let removed = {
            let mut g = self.pool.lock();
            g.conns
                .get(peer)
                .is_some_and(|e| e.conn.stable_id() == failed.stable_id())
                .then(|| g.conns.remove(peer))
                .flatten()
        };
        if let Some(e) = removed {
            self.close_evicted(&e.conn, CloseCode::CANCELLED, "Stale team connection");
        }
    }

    pub fn clear(&self) {
        let drained: Vec<_> = {
            let mut g = self.pool.lock();
            g.clear_gen = g.clear_gen.wrapping_add(1);
            g.conns.drain().map(|(_, e)| e.conn).collect()
        };
        self.dialing
            .lock()
            .retain(|_, lock| Arc::strong_count(lock) > 1);
        for c in drained {
            self.close_evicted(&c, CloseCode::TEAM_OFF, "Team sharing off");
        }
    }

    pub fn sweep_idle(&self) {
        let (now, mut stale) = (Instant::now(), Vec::new());
        self.pool.lock().conns.retain(|_, e| {
            let keep = e.conn.close_reason().is_none()
                && now.saturating_duration_since(e.last_used) < self.idle_ttl;
            if !keep {
                stale.push(e.conn.clone());
            }
            keep
        });
        self.dialing
            .lock()
            .retain(|_, lock| Arc::strong_count(lock) > 1);
        for c in stale {
            self.close_evicted(&c, CloseCode::CANCELLED, "Idle team connection expired");
        }
    }

    fn peer_dial_lock(&self, peer: EndpointId) -> Arc<tokio::sync::Mutex<()>> {
        self.dialing
            .lock()
            .entry(peer)
            .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
            .clone()
    }

    fn next_idle_wait(&self) -> Option<Duration> {
        let now = Instant::now();
        self.pool
            .lock()
            .conns
            .values()
            .map(|e| {
                self.idle_ttl
                    .saturating_sub(now.saturating_duration_since(e.last_used))
            })
            .min()
    }

    fn schedule_idle_reaper(&self) {
        if !self.reaper_started.swap(true, Ordering::AcqRel) {
            let (weak, wake) = (self.weak.clone(), self.reaper_wake.clone());
            tokio::spawn(async move {
                loop {
                    let Some(tr) = weak.upgrade() else { break };
                    tr.sweep_idle();
                    let wait = tr.next_idle_wait();
                    drop(tr);
                    match wait {
                        Some(d) => tokio::select! {
                            () = wake.notified() => {}
                            () = tokio::time::sleep(d.max(Duration::from_millis(1))) => {}
                        },
                        None => wake.notified().await,
                    }
                }
            });
        }
        self.reaper_wake.notify_one();
    }

    fn acquire_lease(&self) -> Result<TeamDialLease> {
        (self.lease_fn)().ok_or_else(|| anyhow!("Team Iroh endpoint is not ready"))
    }

    async fn dial(&self, addr: EndpointAddr, lease: &mut TeamDialLease) -> Result<Connection> {
        let dialer = lease.dialer.clone();
        let res = tokio::select! {
            biased;
            () = lease.wait_shutdown() => Err(anyhow!("Team Iroh endpoint shutting down")),
            r = timeout(STEP_DEADLINE, dialer.connect(addr, TEAM_ALPN)) => match r {
                Ok(Ok(conn)) => Ok(conn),
                Ok(Err(_)) => Err(anyhow!("Teammate unreachable")),
                Err(_) => Err(anyhow!("Timed out dialing teammate")),
            },
        };
        inc(if res.is_ok() {
            &self.metrics.outbound_dials_ok
        } else {
            &self.metrics.outbound_dials_failed
        });
        res
    }

    async fn connect_peer(
        &self,
        peer: &TeamPeerRecord,
        lease: &mut TeamDialLease,
    ) -> Result<(Connection, bool, bool)> {
        self.sweep_idle();
        let id: EndpointId = peer
            .peer_id
            .parse()
            .map_err(|_| anyhow!("Invalid peer endpoint ID"))?;
        ensure!((self.auth_check)(&id), "Teammate access revoked");
        if let Some(e) = self.pool.lock().conns.get_mut(&id)
            && e.conn.close_reason().is_none()
        {
            e.last_used = Instant::now();
            return Ok((e.conn.clone(), true, e.supports_reply_delivery));
        }
        // Serialize cold/reconnecting dial+Hello attempts per peer so concurrent RPCs
        // coalesce onto one connection instead of exceeding the server's per-peer admission cap.
        let dial_lock = self.peer_dial_lock(id);
        let _dial_guard = tokio::select! {
            biased;
            () = lease.wait_shutdown() => bail!("Team Iroh endpoint shutting down"),
            g = dial_lock.lock() => g,
        };
        ensure!((self.auth_check)(&id), "Teammate access revoked");
        let token_before = {
            let mut g = self.pool.lock();
            if let Some(e) = g.conns.get_mut(&id)
                && e.conn.close_reason().is_none()
            {
                e.last_used = Instant::now();
                return Ok((e.conn.clone(), true, e.supports_reply_delivery));
            }
            g.token(&id)
        };
        let conn = self
            .dial(build_addr(id, &peer.relays, &peer.addrs), lease)
            .await?;
        let hello = TeamRequest::Hello {
            version: TEAM_WIRE_VERSION,
            host_id: Some(self.host_id.clone()),
        };
        let supports_reply_delivery = match exchange_with_lease(&conn, &hello, lease).await? {
            TeamResponse::HelloAck {
                supports_reply_delivery,
                ..
            } => supports_reply_delivery,
            other => {
                Close::new(CloseCode::TEAM_REVOKED, "Hello refused").apply(&conn);
                return Err(resp_err(other, "Hello"));
            }
        };
        let mut g = self.pool.lock();
        if !(self.auth_check)(&id) || g.token(&id) != token_before {
            drop(g);
            Close::new(CloseCode::TEAM_REVOKED, "Revoked during connect").apply(&conn);
            bail!("Teammate access revoked");
        }
        if let Some(existing) = g.conns.get(&id)
            && existing.conn.close_reason().is_none()
        {
            let (reuse, caps) = (existing.conn.clone(), existing.supports_reply_delivery);
            drop(g);
            Close::new(CloseCode::CANCELLED, "Duplicate team connection").apply(&conn);
            return Ok((reuse, true, caps));
        }
        g.conns.insert(
            id,
            PooledConn {
                conn: conn.clone(),
                last_used: Instant::now(),
                supports_reply_delivery,
            },
        );
        drop(g);
        self.schedule_idle_reaper();
        Ok((conn, false, supports_reply_delivery))
    }

    pub async fn rpc(&self, peer: &TeamPeerRecord, req: &TeamRequest) -> Result<TeamResponse> {
        self.rpc_checked(peer, req, false).await
    }

    async fn rpc_checked(
        &self,
        peer: &TeamPeerRecord,
        req: &TeamRequest,
        require_reply_delivery: bool,
    ) -> Result<TeamResponse> {
        let id: EndpointId = peer
            .peer_id
            .parse()
            .map_err(|_| anyhow!("Invalid peer endpoint ID"))?;
        let mut lease = self.acquire_lease()?;
        let (conn, was_pooled, supports_replies) = self.connect_peer(peer, &mut lease).await?;
        ensure!(
            !require_reply_delivery || supports_replies,
            "{NO_REPLY_ERR}"
        );
        match exchange_with_lease(&conn, req, &mut lease).await {
            Ok(resp) => {
                if let Some(e) = self.pool.lock().conns.get_mut(&id) {
                    e.last_used = Instant::now();
                }
                Ok(resp)
            }
            Err(_) if was_pooled && (self.auth_check)(&id) => {
                self.evict_if_same(&id, &conn);
                ensure!((self.auth_check)(&id), "Teammate access revoked");
                let (fresh, _, fresh_replies) = self.connect_peer(peer, &mut lease).await?;
                ensure!(!require_reply_delivery || fresh_replies, "{NO_REPLY_ERR}");
                let resp = exchange_with_lease(&fresh, req, &mut lease).await?;
                if let Some(e) = self.pool.lock().conns.get_mut(&id) {
                    e.last_used = Instant::now();
                }
                Ok(resp)
            }
            Err(e) => {
                if was_pooled {
                    self.evict_if_same(&id, &conn);
                }
                Err(e)
            }
        }
    }

    async fn query_share_threads(
        &self,
        p: &TeamPeerRecord,
        grants: &[super::ExternalGrantSummary],
    ) -> (
        HashMap<String, Vec<ExternalThreadSummary>>,
        HashSet<String>,
        bool,
    ) {
        let mut ids: Vec<String> = grants.iter().map(|g| g.share_id.clone()).collect();
        let partial_cap = ids.len() > MAX_WARP_DISCOVERY_PER_PEER;
        if partial_cap {
            let mut cursors = self.share_cursors.lock();
            let c = cursors.entry(p.peer_id.clone()).or_insert(0);
            let start = *c % ids.len();
            *c = (*c + MAX_WARP_DISCOVERY_PER_PEER) % ids.len();
            ids.rotate_left(start);
        }
        let (mut partial, mut truncated, mut map) = (partial_cap, HashSet::new(), HashMap::new());
        let mut wf = FuturesUnordered::new();
        for sid in ids.into_iter().take(MAX_WARP_DISCOVERY_PER_PEER) {
            wf.push(async move {
                let req = TeamRequest::ListWarpThreads {
                    share_id: sid.clone(),
                    min_share_set_version: None,
                };
                (sid, self.rpc(p, &req).await)
            });
        }
        let done = timeout(WARP_DISCOVERY_DEADLINE, async {
            while let Some((sid, wr)) = wf.next().await {
                match wr {
                    Ok(TeamResponse::WarpThreads(wt)) => {
                        if wt.truncated {
                            partial = true;
                            truncated.insert(sid.clone());
                        }
                        map.insert(sid, wt.threads);
                    }
                    _ => partial = true,
                }
            }
        })
        .await;
        if done.is_err() {
            partial = true;
        }
        (map, truncated, partial)
    }

    /// Queries `ListGrants` (and bounded concurrent `ListWarpThreads`) across paired
    /// teammates under [`LIST_GRANTS_DEADLINE`], rotating peer order per call,
    /// preserving unexpired omitted routes on truncated responses, and reporting
    /// unreachable or truncated peers.
    pub async fn list_grants_across_peers(&self) -> Result<PeerGrantsReport> {
        let mut peers = TeamPeersConfig::load_for_host(&self.root, &self.host_id)?.peers;
        if peers.is_empty() {
            return Ok(PeerGrantsReport::default());
        }
        let start = self
            .discovery_cursor
            .fetch_add(MAX_GRANT_FANS, Ordering::Relaxed)
            % peers.len();
        peers.rotate_left(start);
        let all_peers = peers.clone();
        let (mut completed, mut report, mut futs, mut iter) = (
            HashSet::new(),
            PeerGrantsReport::default(),
            FuturesUnordered::new(),
            peers.into_iter(),
        );
        let query = |p: TeamPeerRecord| async move {
            let r = self.rpc(&p, &TeamRequest::ListGrants).await;
            let threads = match &r {
                Ok(TeamResponse::Grants(list)) => self.query_share_threads(&p, &list.grants).await,
                _ => (HashMap::new(), HashSet::new(), false),
            };
            (p, r, threads)
        };
        for p in iter.by_ref().take(MAX_GRANT_FANS) {
            futs.push(query(p));
        }
        let (now, mut per_peer) = (chrono::Utc::now().timestamp_millis(), Vec::new());
        let _ = timeout(LIST_GRANTS_DEADLINE, async {
            while let Some((peer, res, (mut warp_map, truncated_warps, partial))) =
                futs.next().await
            {
                completed.insert(peer.peer_id.clone());
                if let Some(np) = iter.next() {
                    futs.push(query(np));
                }
                let (grants, grants_truncated) = match res {
                    Ok(TeamResponse::Grants(list)) => (list.grants, list.truncated),
                    Ok(other) => {
                        report.unreachable.push(UnreachablePeer::from_peer(
                            &peer,
                            resp_err(other, "ListGrants").to_string(),
                        ));
                        continue;
                    }
                    Err(_) => {
                        report
                            .unreachable
                            .push(UnreachablePeer::from_peer(&peer, "Teammate unreachable"));
                        continue;
                    }
                };
                let ns = oss_namespace(&peer.peer_id);
                let (mut routes, mut preserve) = (Vec::new(), Vec::new());
                for g in grants {
                    let host = g
                        .host_ids
                        .first()
                        .cloned()
                        .unwrap_or_else(|| peer.peer_id.clone());
                    let mk = |k: &str, id: String| RemoteRoute {
                        namespace: ns.clone(),
                        root_share_id: g.share_id.clone(),
                        version: g.version,
                        object_kind: k.into(),
                        object_id: id,
                        owner_id: peer.peer_id.clone(),
                        host_id: host.clone(),
                        expires_at_ms: now.saturating_add(ROUTE_LEASE_MS),
                    };
                    routes.push(mk(g.target_kind.as_str(), g.target_id.clone()));
                    if let Some(threads) = warp_map.remove(&g.share_id) {
                        routes.extend(threads.iter().map(|t| mk("thread", t.id.clone())));
                        if truncated_warps.contains(&g.share_id) {
                            preserve.push(g.share_id.clone());
                        }
                        if !threads.is_empty() {
                            report
                                .member_threads
                                .insert((peer.peer_id.clone(), g.share_id.clone()), threads);
                        }
                    } else {
                        preserve.push(g.share_id.clone());
                    }
                    report.grants.push(DirectoryShare {
                        share_id: g.share_id,
                        owner_id: peer.peer_id.clone(),
                        target_kind: g.target_kind,
                        target_id: g.target_id,
                        title: g.title,
                        summary: None,
                        audience_kind: Some(AudienceKind::Peers),
                        host_ids: g.host_ids,
                        permission: g.permission,
                        version: g.version,
                    });
                }
                if grants_truncated || partial || !preserve.is_empty() {
                    let err = if grants_truncated {
                        "Teammate share list was truncated"
                    } else {
                        "Some warp threads could not be listed"
                    };
                    report
                        .unreachable
                        .push(UnreachablePeer::from_peer(&peer, err));
                }
                per_peer.push((peer.peer_id, ns, routes, preserve, grants_truncated));
            }
        })
        .await;
        for peer in all_peers {
            if !completed.contains(&peer.peer_id) {
                report.unreachable.push(UnreachablePeer::from_peer(
                    &peer,
                    "Teammate listing timed out",
                ));
            }
        }
        if !per_peer.is_empty() {
            let (root, host) = (self.root.clone(), self.host_id.clone());
            tokio::task::spawn_blocking(move || {
                let _g = super::rpcs::lock_share_mutations();
                let current_peers = TeamPeersConfig::load_for_host(&root, &host)?;
                let mut db = TeamSharingDb::open(&root, &host)?;
                for (owner, ns, routes, preserve, grants_truncated) in per_peer {
                    if current_peers.find(&owner).is_some() {
                        db.replace_remote_routes_for_owner(
                            &ns,
                            &owner,
                            &routes,
                            &preserve,
                            grants_truncated,
                            now,
                        )?;
                    }
                }
                Ok::<(), anyhow::Error>(())
            })
            .await
            .context("joining route cache update")??;
        }
        Ok(report)
    }

    fn peer_for_route(&self, r: &RemoteRoute) -> Result<TeamPeerRecord> {
        let id: EndpointId = r
            .owner_id
            .parse()
            .map_err(|_| anyhow!("Invalid peer endpoint ID"))?;
        ensure!((self.auth_check)(&id), "Teammate access revoked");
        TeamPeersConfig::load_for_host(&self.root, &self.host_id)?
            .find(&r.owner_id)
            .cloned()
            .ok_or_else(|| anyhow!("No paired teammate record"))
    }

    async fn cache_discovered_brief_routes(
        &self,
        r: &RemoteRoute,
        rec: &super::ExternalThreadRecords,
    ) {
        let Some(docs) = rec.records.get("artifacts").and_then(Value::as_array) else {
            return;
        };
        let exp = chrono::Utc::now()
            .timestamp_millis()
            .saturating_add(ROUTE_LEASE_MS);
        let ns = oss_namespace(&r.owner_id);
        let brief_routes: Vec<RemoteRoute> = docs
            .iter()
            .filter(|d| d["kind"].as_str() == Some("brief"))
            .filter_map(|d| d["id"].as_str().filter(|s| !s.is_empty()))
            .map(|id| RemoteRoute {
                namespace: ns.clone(),
                root_share_id: r.root_share_id.clone(),
                version: r.version,
                object_kind: "brief".into(),
                object_id: id.to_owned(),
                owner_id: r.owner_id.clone(),
                host_id: r.host_id.clone(),
                expires_at_ms: exp,
            })
            .collect();
        if brief_routes.is_empty() {
            return;
        }
        let (root, host, owner) = (self.root.clone(), self.host_id.clone(), r.owner_id.clone());
        let _ = tokio::task::spawn_blocking(move || {
            let _g = super::rpcs::lock_share_mutations();
            if TeamPeersConfig::load_for_host(&root, &host)?
                .find(&owner)
                .is_some()
            {
                TeamSharingDb::open(&root, &host)?.upsert_remote_routes_batch(&brief_routes)?;
            }
            Ok::<(), anyhow::Error>(())
        })
        .await;
    }
}

impl ExternalTeamTransport for IrohTeamTransport {
    fn read_thread<'a>(
        &'a self,
        r: &'a RemoteRoute,
        view: ThreadView,
        before: Option<i64>,
    ) -> ExtFut<'a, ExternalReadThreadResponse> {
        Box::pin(async move {
            let req = TeamRequest::ReadThread {
                share_id: r.root_share_id.clone(),
                thread_id: r.object_id.clone(),
                view,
                before,
                min_share_set_version: None,
            };
            match self.rpc(&self.peer_for_route(r)?, &req).await? {
                TeamResponse::Thread(resp) => {
                    if let ExternalReadThreadResponse::Records(ref rec) = resp {
                        self.cache_discovered_brief_routes(r, rec).await;
                    }
                    Ok(resp)
                }
                other => Err(resp_err(other, "ReadThread")),
            }
        })
    }

    fn read_brief<'a>(
        &'a self,
        r: &'a RemoteRoute,
        id: &'a str,
    ) -> ExtFut<'a, Option<ExternalBrief>> {
        Box::pin(async move {
            let req = TeamRequest::ReadBrief {
                share_id: r.root_share_id.clone(),
                brief_id: id.into(),
                min_share_set_version: None,
            };
            match self.rpc(&self.peer_for_route(r)?, &req).await? {
                TeamResponse::Brief { brief } => Ok(brief),
                other => Err(resp_err(other, "ReadBrief")),
            }
        })
    }

    fn warp_send<'a>(
        &'a self,
        r: &'a RemoteRoute,
        from: &'a str,
        req_id: &'a str,
        kind: ExternalContextKind,
        text: &'a str,
    ) -> ExtFut<'a, Value> {
        Box::pin(async move {
            let p = self.peer_for_route(r)?;
            let is_request = kind == ExternalContextKind::Request;
            if is_request {
                let mut lease = self.acquire_lease()?;
                let (_, _, supports_replies) = self.connect_peer(&p, &mut lease).await?;
                ensure!(supports_replies, "{NO_REPLY_ERR}");
                drop(lease);
                let (root, host) = (self.root.clone(), self.host_id.clone());
                let route = RemoteRequestRoute {
                    request_id: req_id.into(),
                    peer_id: r.owner_id.clone(),
                    caller_thread_id: from.into(),
                    share_id: r.root_share_id.clone(),
                    deadline_ms: chrono::Utc::now()
                        .timestamp_millis()
                        .saturating_add(REQUEST_ROUTE_TTL_MS),
                    state: "pending".into(),
                };
                tokio::task::spawn_blocking(move || {
                    TeamSharingDb::open(&root, &host)?.upsert_request_route(&route)
                })
                .await
                .context("joining request route save")??;
            }
            let req = TeamRequest::WarpSend {
                share_id: r.root_share_id.clone(),
                thread_id: r.object_id.clone(),
                from_thread_id: from.into(),
                request_id: req_id.into(),
                kind,
                text: text.into(),
                min_share_set_version: None,
            };
            match self.rpc_checked(&p, &req, is_request).await? {
                TeamResponse::WarpSent {
                    request_id,
                    queued_id,
                } => {
                    ensure!(request_id == req_id, "Unexpected WarpSend response");
                    Ok(json!({"requestId": request_id, "queuedId": queued_id}))
                }
                other => Err(resp_err(other, "WarpSend")),
            }
        })
    }
}

pub fn shared_transport(c: &Core) -> Arc<IrohTeamTransport> {
    TRANSPORTS
        .lock()
        .entry((c.state.root.clone(), c.state.host.clone()))
        .or_insert_with(|| IrohTeamTransport::for_daemon(c))
        .clone()
}

pub(crate) fn evict_peer_in_all_transports(root: &Path, peer: &EndpointId) {
    let list: Vec<_> = TRANSPORTS
        .lock()
        .iter()
        .filter(|((r, _), _)| r == root)
        .map(|(_, t)| t.clone())
        .collect();
    list.iter().for_each(|t| t.evict(peer));
}

pub(crate) fn clear_outbound_pool(root: &Path) {
    let list: Vec<_> = TRANSPORTS
        .lock()
        .iter()
        .filter(|((r, _), _)| r == root)
        .map(|(_, t)| t.clone())
        .collect();
    list.iter().for_each(|t| t.clear());
}
