//! Paired OSS teammates (`<root>/team-peers.toml`) and single-use, short-lived,
//! brute-force-rate-limited 2-step zero-server pairing (`TeamPairOffers`).

use std::{
    collections::{HashMap, HashSet, VecDeque},
    net::SocketAddr,
    path::{Path, PathBuf},
    str::FromStr,
    sync::{Arc, LazyLock},
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use aws_lc_rs::{constant_time::verify_slices_are_equal, rand::SecureRandom as _};
use parking_lot::{Mutex, RwLock};
use river_pilot_net::{EndpointId, RelayUrl};
use serde::{Deserialize, Serialize};
use tokio::sync::oneshot;
use uuid::Uuid;

pub const PEERS_FILE: &str = "team-peers.toml";
/// Validity window for a generated 6-digit pairing offer (10 min).
pub const PAIR_OFFER_TTL: Duration = Duration::from_secs(600);
/// Failed 6-digit guesses before an active offer is burned immediately.
pub const PAIR_MAX_ATTEMPTS: usize = 5;
/// Failed 6-digit guesses per remote `EndpointId` in one TTL window.
pub const PAIR_PEER_MAX_ATTEMPTS: usize = 5;
const MAX_NAME: usize = 80;
const MAX_PEERS: usize = 256;
const MAX_HINTS: usize = 16;
const MAX_RATE_LIMIT_PEERS: usize = 256;

type PeerSet = Arc<RwLock<HashSet<EndpointId>>>;
pub type SubmittedAttempt = (
    String,
    Vec<String>,
    Vec<String>,
    Duration,
    oneshot::Receiver<PairDecision>,
);
static PEER_SETS: LazyLock<Mutex<HashMap<PathBuf, PeerSet>>> = LazyLock::new(Default::default);
static OFFERS: LazyLock<Mutex<HashMap<PathBuf, Arc<TeamPairOffers>>>> =
    LazyLock::new(Default::default);

fn peer_set_from(cfg: &TeamPeersConfig) -> HashSet<EndpointId> {
    cfg.peers
        .iter()
        .filter_map(|p| p.peer_id.parse().ok())
        .collect()
}

pub fn shared_peer_set(root: &Path, host_id: &str) -> PeerSet {
    PEER_SETS
        .lock()
        .entry(root.to_path_buf())
        .or_insert_with(|| {
            let set = TeamPeersConfig::load_for_host(root, host_id)
                .map(|c| peer_set_from(&c))
                .unwrap_or_default();
            Arc::new(RwLock::new(set))
        })
        .clone()
}

/// Zero-I/O in-memory check used by [`river_pilot_net::Protocol::knows`].
pub fn is_known_peer_in_memory(root: &Path, host_id: &str, id: &EndpointId) -> bool {
    shared_peer_set(root, host_id).read().contains(id)
}

/// Invalidates stale `<root>/team-peers.toml` left behind when an older build
/// performs a Full reset (replacing `host_id` without knowing about `team-peers.toml`).
pub fn reconcile_peers_host_identity(root: &Path, host_id: &str) -> Result<bool> {
    let p = TeamPeersConfig::path(root);
    if !p.exists() {
        return Ok(false);
    }
    let mismatch = match TeamPeersConfig::load(root) {
        Ok(cfg) => cfg.host_id.as_deref() != Some(host_id),
        Err(_) => true,
    };
    if mismatch {
        remove_peers_file(root)?;
        return Ok(true);
    }
    Ok(false)
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TeamPeerRecord {
    pub peer_id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub relays: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub addrs: Vec<String>,
    #[serde(default)]
    pub added_at_ms: i64,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase")]
pub struct TeamPeersConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_id: Option<String>,
    #[serde(default)]
    pub peers: Vec<TeamPeerRecord>,
}

pub fn normalize_peer_name(raw: &str) -> Result<String> {
    let s: String = raw
        .trim()
        .chars()
        .filter(|&c| {
            !c.is_control()
                && !matches!(
                    c,
                    '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{FEFF}'
                )
        })
        .take(MAX_NAME)
        .collect();
    ensure!(!s.is_empty(), "Teammate name must not be empty");
    Ok(s)
}

fn clean_list<T: FromStr + ToString>(items: Vec<String>, label: &str) -> Result<Vec<String>>
where
    T::Err: std::error::Error + Send + Sync + 'static,
{
    ensure!(
        items.len() <= MAX_HINTS,
        "Too many {label} entries (max {MAX_HINTS})"
    );
    let mut out = Vec::new();
    for raw in items {
        let t = raw.trim();
        if !t.is_empty() {
            let s = t
                .parse::<T>()
                .with_context(|| format!("Invalid {label}"))?
                .to_string();
            if !out.contains(&s) {
                out.push(s);
            }
        }
    }
    Ok(out)
}

pub(crate) fn validate_hints(r: Vec<String>, a: Vec<String>) -> Result<(Vec<String>, Vec<String>)> {
    Ok((
        clean_list::<RelayUrl>(r, "relay URL")?,
        clean_list::<SocketAddr>(a, "socket addr")?,
    ))
}

impl TeamPeersConfig {
    pub fn path(root: &Path) -> PathBuf {
        root.join(PEERS_FILE)
    }
    pub fn load(root: &Path) -> Result<Self> {
        let p = Self::path(root);
        match fs_err::read_to_string(&p) {
            Ok(s) => toml::from_str(&s).with_context(|| format!("parsing {}", p.display())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e).with_context(|| format!("reading {}", p.display())),
        }
    }
    pub fn load_for_host(root: &Path, host_id: &str) -> Result<Self> {
        let cfg = Self::load(root)?;
        if cfg.host_id.as_deref() != Some(host_id) {
            return Ok(Self::default());
        }
        Ok(cfg)
    }
    pub fn save(&self, root: &Path, host_id: &str) -> Result<()> {
        ensure!(!host_id.trim().is_empty(), "host_id must not be empty");
        let mut stamped = self.clone();
        stamped.host_id = Some(host_id.to_owned());
        let text = (!stamped.peers.is_empty())
            .then(|| toml::to_string_pretty(&stamped).context("encoding team-peers.toml"))
            .transpose()?;
        // Seed the in-memory peer set BEFORE writing disk so a cold cache diffs the prior file.
        let set = shared_peer_set(root, host_id);
        crate::config::write_side_file_or_remove(&Self::path(root), text.as_deref())?;
        let next = peer_set_from(&stamped);
        let removed: Vec<EndpointId> = {
            let mut g = set.write();
            let dropped: Vec<EndpointId> = g.difference(&next).copied().collect();
            *g = next;
            dropped
        };
        if !removed.is_empty() {
            for id in &removed {
                super::iroh_transport::evict_peer_in_all_transports(root, id);
            }
            if let Ok(Some(mut db)) = super::TeamSharingDb::open_if_exists(root) {
                for id in &removed {
                    let s = id.to_string();
                    let _ = db.delete_remote_routes_for_owner(&super::oss_namespace(&s), &s);
                }
            }
        }
        Ok(())
    }
    pub fn has_any_peers_for_host(root: &Path, host_id: &str) -> Result<bool> {
        Ok(!Self::load_for_host(root, host_id)?.peers.is_empty())
    }
    pub fn find(&self, peer_id: &str) -> Option<&TeamPeerRecord> {
        self.peers.iter().find(|p| p.peer_id == peer_id)
    }
    pub fn upsert(
        &mut self,
        peer_id: EndpointId,
        name: &str,
        relays: Vec<String>,
        addrs: Vec<String>,
        added_at_ms: i64,
    ) -> Result<TeamPeerRecord> {
        let (name, (relays, addrs)) = (normalize_peer_name(name)?, validate_hints(relays, addrs)?);
        let id = peer_id.to_string();
        let rec = TeamPeerRecord {
            peer_id: id.clone(),
            name,
            relays,
            addrs,
            added_at_ms,
        };
        if let Some(ex) = self.peers.iter_mut().find(|p| p.peer_id == id) {
            *ex = rec.clone();
        } else {
            ensure!(
                self.peers.len() < MAX_PEERS,
                "Paired teammate limit ({MAX_PEERS}) reached"
            );
            self.peers.push(rec.clone());
        }
        Ok(rec)
    }
    pub fn remove(&mut self, peer_id: &str) -> bool {
        let n = self.peers.len();
        self.peers.retain(|p| p.peer_id != peer_id);
        self.peers.len() != n
    }
}

pub fn remove_peers_file(root: &Path) -> Result<()> {
    let p = TeamPeersConfig::path(root);
    if p.exists() {
        let owned = crate::reset_fs::Owned::resolve(root, crate::reset_fs::home().as_deref())?;
        crate::reset_fs::remove_owned(&owned, &p)?;
    }
    if let Some(set) = PEER_SETS.lock().get(root).cloned() {
        set.write().clear();
    }
    super::iroh_transport::clear_outbound_pool(root);
    if let Ok(Some(mut db)) = super::TeamSharingDb::open_if_exists(root) {
        let _ = db.delete_all_oss_remote_routes();
    }
    Ok(())
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TeamPairOfferView {
    pub offer_id: String,
    pub code: String,
    pub endpoint_id: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub relays: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub addrs: Vec<String>,
    pub expires_at_ms: i64,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PendingPairAttemptView {
    pub attempt_id: String,
    pub offer_id: String,
    pub peer_id: String,
    pub peer_name: String,
    pub expires_at_ms: i64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PairDecision {
    Allowed { local_name: String },
    Denied,
}

#[derive(Debug, PartialEq, Eq)]
pub enum PairAttemptError {
    NoOffer,
    Expired,
    RateLimited,
    InvalidCode,
    InvalidRequest,
    Busy,
}

impl PairAttemptError {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::NoOffer => "No active pairing offer",
            Self::Expired => "Pairing offer expired",
            Self::RateLimited => "Too many pairing attempts",
            Self::InvalidCode => "Invalid pairing code",
            Self::InvalidRequest => "Invalid pairing request",
            Self::Busy => "Another pairing attempt is awaiting confirmation",
        }
    }
}

struct Pending {
    id: String,
    peer: EndpointId,
    name: String,
    tx: oneshot::Sender<PairDecision>,
}
struct Offer {
    id: String,
    code: String,
    exp_ms: i64,
    fails: usize,
    pending: Option<Pending>,
}
#[derive(Default)]
struct OfferState {
    active: Option<Offer>,
    peer_fails: HashMap<EndpointId, VecDeque<i64>>,
    active_joins: usize,
}

impl OfferState {
    fn clear(&mut self) -> bool {
        let Some(old) = self.active.take() else {
            return false;
        };
        if let Some(p) = old.pending {
            let _ = p.tx.send(PairDecision::Denied);
        }
        true
    }
    fn expire(&mut self, now: i64) -> bool {
        self.active.as_ref().is_some_and(|o| now >= o.exp_ms) && self.clear()
    }
    fn prune_fails(&mut self, now: i64) {
        let cut = now.saturating_sub(PAIR_OFFER_TTL.as_millis() as i64);
        self.peer_fails.retain(|_, q| {
            while q.front().is_some_and(|t| *t < cut) {
                q.pop_front();
            }
            !q.is_empty()
        });
    }
    fn record_fail(&mut self, peer: EndpointId, now: i64) {
        self.prune_fails(now);
        if !self.peer_fails.contains_key(&peer)
            && self.peer_fails.len() >= MAX_RATE_LIMIT_PEERS
            && let Some(oldest) = self
                .peer_fails
                .iter()
                .min_by_key(|(_, q)| q.back().copied().unwrap_or(i64::MIN))
                .map(|(k, _)| *k)
        {
            self.peer_fails.remove(&oldest);
        }
        self.peer_fails.entry(peer).or_default().push_back(now);
    }
}

#[derive(Default)]
pub struct TeamPairOffers {
    inner: Mutex<OfferState>,
}

fn random_six_digits() -> Result<String> {
    let rng = aws_lc_rs::rand::SystemRandom::new();
    loop {
        let mut b = [0u8; 4];
        rng.fill(&mut b)
            .map_err(|_| anyhow::anyhow!("CSPRNG failed"))?;
        let v = u32::from_be_bytes(b);
        if v < 4_294_000_000 {
            return Ok(format!("{:06}", v % 1_000_000));
        }
    }
}

impl TeamPairOffers {
    pub fn start_offer(
        &self,
        ep: EndpointId,
        relays: Vec<String>,
        addrs: Vec<String>,
        now: i64,
        ttl: Duration,
    ) -> Result<TeamPairOfferView> {
        let ((relays, addrs), code, id) = (
            validate_hints(relays, addrs)?,
            random_six_digits()?,
            Uuid::new_v4().to_string(),
        );
        let exp_ms = now.saturating_add(ttl.as_millis() as i64);
        let mut g = self.inner.lock();
        g.prune_fails(now);
        g.clear();
        g.active = Some(Offer {
            id: id.clone(),
            code: code.clone(),
            exp_ms,
            fails: 0,
            pending: None,
        });
        Ok(TeamPairOfferView {
            offer_id: id,
            code,
            endpoint_id: ep.to_string(),
            relays,
            addrs,
            expires_at_ms: exp_ms,
        })
    }
    pub fn has_active(&self, now: i64) -> bool {
        let mut g = self.inner.lock();
        g.expire(now);
        g.active.is_some() || g.active_joins > 0
    }

    /// Holds an active pairing lease (used by inbound `on_pair` and outbound pairing dials)
    /// so a 0-shares/0-peers host keeps the unified Iroh endpoint alive through confirmation
    /// and `PairOk` flush, then tears it back down when dropped.
    pub fn begin_join(self: &Arc<Self>) -> PairJoinGuard {
        self.inner.lock().active_joins += 1;
        PairJoinGuard {
            offers: self.clone(),
        }
    }
    pub fn pending(&self, now: i64) -> Option<PendingPairAttemptView> {
        let mut g = self.inner.lock();
        g.expire(now);
        let (o, p) = (g.active.as_ref()?, g.active.as_ref()?.pending.as_ref()?);
        Some(PendingPairAttemptView {
            attempt_id: p.id.clone(),
            offer_id: o.id.clone(),
            peer_id: p.peer.to_string(),
            peer_name: p.name.clone(),
            expires_at_ms: o.exp_ms,
        })
    }
    pub fn submit_attempt(
        &self,
        peer: EndpointId,
        code: &str,
        name: &str,
        relays: Vec<String>,
        addrs: Vec<String>,
        now: i64,
    ) -> std::result::Result<SubmittedAttempt, PairAttemptError> {
        let Ok(name) = normalize_peer_name(name) else {
            return Err(PairAttemptError::InvalidRequest);
        };
        let Ok((relays, addrs)) = validate_hints(relays, addrs) else {
            return Err(PairAttemptError::InvalidRequest);
        };
        let mut g = self.inner.lock();
        if g.expire(now) {
            return Err(PairAttemptError::Expired);
        }
        if g.active.is_none() {
            return Err(PairAttemptError::NoOffer);
        }
        let cut = now.saturating_sub(PAIR_OFFER_TTL.as_millis() as i64);
        let fails = g
            .peer_fails
            .get(&peer)
            .map_or(0, |q| q.iter().filter(|t| **t >= cut).count());
        if fails >= PAIR_PEER_MAX_ATTEMPTS {
            return Err(PairAttemptError::RateLimited);
        }
        let o = g.active.as_mut().expect("active checked");
        if o.pending.is_some() {
            return Err(PairAttemptError::Busy);
        }
        let ok = code.len() == o.code.len()
            && verify_slices_are_equal(code.as_bytes(), o.code.as_bytes()).is_ok();
        if !ok {
            o.fails += 1;
            let burned = o.fails >= PAIR_MAX_ATTEMPTS;
            g.record_fail(peer, now);
            if burned {
                g.clear();
                return Err(PairAttemptError::RateLimited);
            }
            return Err(PairAttemptError::InvalidCode);
        }
        let remaining = Duration::from_millis(o.exp_ms.saturating_sub(now).max(1) as u64);
        let (id, (tx, rx)) = (Uuid::new_v4().to_string(), oneshot::channel());
        o.pending = Some(Pending {
            id: id.clone(),
            peer,
            name,
            tx,
        });
        Ok((id, relays, addrs, remaining, rx))
    }
    /// Burns the active offer when a pending attempt aborts (disconnect/timeout).
    pub fn abort_pending_attempt(&self, id: &str) {
        let mut g = self.inner.lock();
        if g.active
            .as_ref()
            .and_then(|o| o.pending.as_ref())
            .is_some_and(|p| p.id == id)
        {
            g.clear();
        }
    }
    pub fn confirm_attempt(
        &self,
        id: &str,
        allow: bool,
        local_name: &str,
        now: i64,
    ) -> Result<(EndpointId, String)> {
        let local_name = if allow {
            normalize_peer_name(local_name)?
        } else {
            String::new()
        };
        let mut g = self.inner.lock();
        ensure!(!g.expire(now), "Pairing offer expired");
        let o = g.active.as_mut().context("No active pairing offer")?;
        let p = o.pending.take().context("No pending pairing attempt")?;
        if p.id != id {
            o.pending = Some(p);
            bail!("Pairing attempt ID mismatch");
        }
        let out = (p.peer, p.name);
        // Single-use: consume the offer on BOTH allow and deny so a leaked code cannot re-prompt.
        g.active = None;
        let _ = p.tx.send(if allow {
            PairDecision::Allowed { local_name }
        } else {
            PairDecision::Denied
        });
        Ok(out)
    }
    pub fn cancel_offer(&self) -> bool {
        self.inner.lock().clear()
    }
}

pub struct PairJoinGuard {
    offers: Arc<TeamPairOffers>,
}

impl Drop for PairJoinGuard {
    fn drop(&mut self) {
        let mut g = self.offers.inner.lock();
        g.active_joins = g.active_joins.saturating_sub(1);
    }
}

pub fn shared_offers(root: &Path) -> Arc<TeamPairOffers> {
    OFFERS.lock().entry(root.to_path_buf()).or_default().clone()
}
