use std::{
    collections::HashMap,
    path::Path,
    sync::{Arc, LazyLock},
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail, ensure};
use futures_util::StreamExt;
use rusqlite::{OptionalExtension, params};
use serde_json::{Value, json};
use tokio::sync::Semaphore;

use crate::{app::Core, credentials::Operation, store::Store};

const LOOKUPS: usize = 4;
static REFRESHES: Semaphore = Semaphore::const_new(LOOKUPS);

/// How long a `remote_url -> canonical_url` answer from `gh repo view` stays
/// fresh in memory before re-checking GitHub for a repository rename or transfer.
const CANONICAL_TTL: Duration = Duration::from_secs(6 * 60 * 60);

/// How long a failed canonicalization attempt backs off per distinct remote URL
/// so offline or unauthenticated hosts do not re-invoke `gh` for every worktree.
const CANONICAL_FAILURE_TTL: Duration = Duration::from_secs(5 * 60);

#[derive(Clone, Debug)]
enum CanonicalEntry {
    Resolved { url: String, checked_at: Instant },
    Failed { checked_at: Instant },
}

#[derive(Default)]
pub(crate) struct CanonicalCache {
    entries: parking_lot::Mutex<HashMap<String, CanonicalEntry>>,
    in_flight: parking_lot::Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
}

static CANONICAL_REPOS: LazyLock<CanonicalCache> = LazyLock::new(CanonicalCache::default);

/// Cached repository state read from `repo_urls` before refreshing a workspace,
/// used to preserve an already-canonicalized URL when `gh` is unavailable or
/// paused for low quota.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct CachedRepo {
    pub(crate) url: Option<String>,
    pub(crate) remote_url: Option<String>,
}

/// The result of resolving one workspace's GitHub repository URL.
#[derive(Clone, Debug, PartialEq, Eq)]
struct ResolvedRepo {
    url: String,
    remote_url: Option<String>,
}

enum Canonical {
    Resolved(String),
    Skipped,
}

impl CanonicalCache {
    fn fresh_entry(&self, remote_url: &str) -> Option<Canonical> {
        let entries = self.entries.lock();
        match entries.get(remote_url)? {
            CanonicalEntry::Resolved { url, checked_at }
                if checked_at.elapsed() < CANONICAL_TTL =>
            {
                Some(Canonical::Resolved(url.clone()))
            }
            CanonicalEntry::Failed { checked_at }
                if checked_at.elapsed() < CANONICAL_FAILURE_TTL =>
            {
                Some(Canonical::Skipped)
            }
            _ => None,
        }
    }

    async fn canonicalize<'a, Q, F, Fut>(
        &self,
        operation: &'a Operation,
        cwd: &'a str,
        remote_url: &str,
        quota_paused: Q,
        gh_view: F,
    ) -> Canonical
    where
        Q: Fn() -> bool,
        F: FnOnce(&'a Operation, &'a str, Option<String>) -> Fut,
        Fut: std::future::Future<Output = Result<String>>,
    {
        if let Some(cached) = self.fresh_entry(remote_url) {
            return cached;
        }
        let Some(slug) = remote_url.strip_prefix("https://github.com/") else {
            return Canonical::Skipped;
        };
        let lock = {
            let mut in_flight = self.in_flight.lock();
            in_flight
                .entry(remote_url.to_owned())
                .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
                .clone()
        };
        let guard = lock.lock().await;
        let outcome = if let Some(cached) = self.fresh_entry(remote_url) {
            cached
        } else if quota_paused() {
            // Do not record a failure when paused so canonicalization resumes
            // as soon as the quota window resets.
            Canonical::Skipped
        } else {
            match gh_view(operation, cwd, Some(slug.to_owned()))
                .await
                .and_then(|output| parse_github_repo_url(&output))
            {
                Ok(canonical) => {
                    self.entries.lock().insert(
                        remote_url.to_owned(),
                        CanonicalEntry::Resolved {
                            url: canonical.clone(),
                            checked_at: Instant::now(),
                        },
                    );
                    Canonical::Resolved(canonical)
                }
                Err(_) => {
                    self.entries.lock().insert(
                        remote_url.to_owned(),
                        CanonicalEntry::Failed {
                            checked_at: Instant::now(),
                        },
                    );
                    Canonical::Skipped
                }
            }
        };
        drop(guard);
        let mut in_flight = self.in_flight.lock();
        if in_flight
            .get(remote_url)
            .is_some_and(|entry| Arc::strong_count(entry) == 2)
        {
            in_flight.remove(remote_url);
        }
        outcome
    }
}

/// The cache row for a workspace. A thread an earlier build ran over ssh
/// keeps that build's `[remote, cwd]` key, so it only ever sees the URL
/// that build resolved on the remote, never a local repository that shares
/// the path.
fn key_for(remote: Option<&str>, cwd: &str) -> String {
    json!([remote, cwd]).to_string()
}

fn key(cwd: &str) -> String {
    key_for(None, cwd)
}

impl Store {
    /// The repository URL of each thread this daemon owns, as it resolved
    /// it. A replica's URL is its owner's to send: the path of a thread on
    /// another host can be a different repository here, or none.
    pub fn repo_urls(&self) -> Result<HashMap<String, String>> {
        let known: HashMap<String, String> = self
            .conn
            .prepare("SELECT id, json_extract(body,'$.url') FROM repo_urls WHERE json_extract(body,'$.url') IS NOT NULL")?
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        let mut query = self.conn.prepare(
            "SELECT id, json_extract(body,'$.cwd'), json_extract(body,'$.remote') FROM threads WHERE json_extract(body,'$.host')=?1",
        )?;
        let mut rows = query.query([&self.host])?;
        let mut urls = HashMap::new();
        while let Some(row) = rows.next()? {
            let cwd: String = row.get(1)?;
            let remote: Option<String> = row.get(2)?;
            if let Some(url) = known.get(&key_for(remote.as_deref(), &cwd)) {
                urls.insert(row.get(0)?, url.clone());
            }
        }
        Ok(urls)
    }

    /// The host that owns each thread this store holds.
    fn thread_hosts(&self) -> Result<HashMap<String, String>> {
        Ok(self
            .conn
            .prepare("SELECT id, coalesce(json_extract(body,'$.host'),'') FROM threads")?
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?)
    }

    /// The GitHub repository URL of `id`'s workspace, once resolved.
    pub fn repo_url(&self, id: &str) -> Result<Option<String>> {
        let thread = self.thread(id)?;
        Ok(self
            .conn
            .query_row(
                "SELECT json_extract(body,'$.url') FROM repo_urls WHERE id=?1",
                [key_for(thread.remote.as_deref(), &thread.cwd)],
                |row| row.get(0),
            )
            .optional()?
            .flatten())
    }

    /// Marks the workspaces due a repository lookup as checked now and
    /// returns their directories: every local workspace owned by this host, or
    /// only `cwd`. A workspace with a non-retired thread is due five minutes
    /// after its last lookup; the sweep doubles that for each consecutive
    /// failure, up to 64 times. A workspace used only by retired threads stops
    /// periodic re-sweeps once it has a cached URL, while unresolved or
    /// interrupted rows keep retrying with the normal TTL and backoff.
    pub(crate) fn claim_stale_repos(&mut self, cwd: Option<&str>) -> Result<Vec<String>> {
        let tx = self.conn.write_transaction()?;
        let mut stale = Vec::new();
        {
            let mut query = tx.prepare(
                "SELECT json_extract(body,'$.cwd'), \
                 MAX(CASE WHEN coalesce(json_extract(body,'$.placement'),'')!='retired' THEN 1 ELSE 0 END) \
                 FROM threads \
                 WHERE json_extract(body,'$.remote') IS NULL \
                   AND json_extract(body,'$.deleted') IS NOT 1 \
                   AND coalesce(json_extract(body,'$.host'),'') IN ('', ?2) \
                   AND json_extract(body,'$.cwd') IS NOT NULL \
                   AND (?1 IS NULL OR json_extract(body,'$.cwd')=?1) \
                 GROUP BY json_extract(body,'$.cwd')",
            )?;
            let mut due = tx.prepare(
                "SELECT NOT EXISTS(SELECT 1 FROM repo_urls WHERE id=?1 AND julianday(json_extract(body,'$.checkedAt'))>julianday('now',printf('-%d minutes',5*CASE WHEN ?2 THEN 1<<min(coalesce(json_extract(body,'$.failures'),0),6) ELSE 1 END)))",
            )?;
            let mut resolved = tx.prepare(
                "SELECT EXISTS(SELECT 1 FROM repo_urls WHERE id=?1 AND json_extract(body,'$.url') IS NOT NULL)",
            )?;
            let mut claim = tx.prepare(
                "INSERT INTO repo_urls VALUES(?1,json_object('checkedAt',strftime('%Y-%m-%dT%H:%M:%fZ','now'))) ON CONFLICT(id) DO UPDATE SET body=json_set(body,'$.checkedAt',strftime('%Y-%m-%dT%H:%M:%fZ','now'))",
            )?;
            let backoff = cwd.is_none();
            let mut rows = query.query(params![cwd, &self.host])?;
            while let Some(row) = rows.next()? {
                let cwd: String = row.get(0)?;
                let has_live: i64 = row.get(1)?;
                let key = key(&cwd);
                let skip_retired = backoff
                    && has_live == 0
                    && resolved.query_row([&key], |r| r.get::<_, bool>(0))?;
                if !skip_retired
                    && due.query_row(params![&key, backoff], |r| r.get::<_, bool>(0))?
                {
                    claim.execute([&key])?;
                    stale.push(cwd);
                }
            }
        }
        tx.commit()?;
        Ok(stale)
    }

    pub(crate) fn cached_repos(&self, cwds: &[String]) -> Result<HashMap<String, CachedRepo>> {
        let mut query = self.conn.prepare(
            "SELECT json_extract(body,'$.url'), json_extract(body,'$.remoteUrl') FROM repo_urls WHERE id=?1",
        )?;
        let mut out = HashMap::new();
        for cwd in cwds {
            if let Some((url, remote_url)) = query
                .query_row([key(cwd)], |row| {
                    Ok((
                        row.get::<_, Option<String>>(0)?,
                        row.get::<_, Option<String>>(1)?,
                    ))
                })
                .optional()?
            {
                out.insert(cwd.clone(), CachedRepo { url, remote_url });
            }
        }
        Ok(out)
    }

    #[cfg(test)]
    pub(crate) fn record_repo_lookups(
        &mut self,
        lookups: &[(String, Result<String>)],
    ) -> Result<()> {
        let resolved: Vec<(String, Result<ResolvedRepo>)> = lookups
            .iter()
            .map(|(cwd, result)| {
                let mapped = match result {
                    Ok(url) => Ok(ResolvedRepo {
                        url: url.clone(),
                        remote_url: None,
                    }),
                    Err(error) => Err(anyhow::anyhow!("{error:#}")),
                };
                (cwd.clone(), mapped)
            })
            .collect();
        self.record_resolved_lookups(&resolved)
    }

    fn record_resolved_lookups(
        &mut self,
        lookups: &[(String, Result<ResolvedRepo>)],
    ) -> Result<()> {
        let tx = self.conn.write_transaction()?;
        {
            let mut resolved_with_remote = tx.prepare(
                "UPDATE repo_urls SET body=json_remove(json_set(body,'$.url',?2,'$.remoteUrl',?3,'$.checkedAt',strftime('%Y-%m-%dT%H:%M:%fZ','now')),'$.error','$.failures') WHERE id=?1",
            )?;
            let mut resolved_without_remote = tx.prepare(
                "UPDATE repo_urls SET body=json_remove(json_set(body,'$.url',?2,'$.checkedAt',strftime('%Y-%m-%dT%H:%M:%fZ','now')),'$.remoteUrl','$.error','$.failures') WHERE id=?1",
            )?;
            let mut failed = tx.prepare(
                "UPDATE repo_urls SET body=json_set(body,'$.error',?2,'$.checkedAt',strftime('%Y-%m-%dT%H:%M:%fZ','now'),'$.failures',coalesce(json_extract(body,'$.failures'),0)+1) WHERE id=?1",
            )?;
            for (cwd, result) in lookups {
                match result {
                    Ok(ResolvedRepo {
                        url,
                        remote_url: Some(remote_url),
                    }) => resolved_with_remote.execute(params![key(cwd), url, remote_url])?,
                    Ok(ResolvedRepo {
                        url,
                        remote_url: None,
                    }) => resolved_without_remote.execute(params![key(cwd), url])?,
                    Err(error) => failed.execute(params![key(cwd), format!("{error:#}")])?,
                };
            }
        }
        tx.commit()?;
        Ok(())
    }
}

pub fn schedule(core: &Core, id: &str) {
    let core = core.clone();
    let id = id.to_owned();
    core.runtime().spawn(async move {
        if let Err(error) = refresh(&core, &id).await {
            tracing::warn!(thread = %id, error = format!("{error:#}"), "resolving workspace GitHub repository");
        }
    });
}

/// Starts lookups for every workspace due one; see `claim_stale_repos`.
pub async fn refresh_all(core: &Core) -> Result<()> {
    let (stale, existing, before) = {
        let mut store = core.state.store.lock();
        let stale = store.claim_stale_repos(None)?;
        let existing = store.cached_repos(&stale)?;
        (stale, existing, store.repo_urls()?)
    };
    if !stale.is_empty() {
        let core = core.clone();
        core.runtime().spawn(async move {
            if let Err(error) = resolve(&core, stale, existing, before).await {
                tracing::error!(
                    error = format!("{error:#}"),
                    "recording workspace GitHub repositories"
                );
            }
        });
    }
    Ok(())
}

async fn refresh(core: &Core, id: &str) -> Result<()> {
    let (stale, existing, before) = {
        let mut store = core.state.store.lock();
        let thread = store.thread(id)?;
        if thread.remote.is_some() {
            return Ok(());
        }
        let stale = store.claim_stale_repos(Some(&thread.cwd))?;
        let existing = store.cached_repos(&stale)?;
        (stale, existing, store.repo_urls()?)
    };
    if stale.is_empty() {
        return publish(core, before);
    }
    resolve(core, stale, existing, before).await
}

/// Sends `river-pilot-repo-urls` unless `urls`, this daemon's map, is the one last
/// sent.
///
/// Peers get `urls` alone, the threads this daemon owns, so no copy of a
/// peer's own threads goes back to it; an older peer would lay that copy
/// over its own newer URLs. Windows get `merged` (`to_windows`): a window
/// replaces the map it holds with each one, so this daemon's threads alone
/// would unlink every peer's.
///
/// The phones' copy is read from the store and queued under the same lock,
/// so concurrent refreshes queue their maps in order and the last one a
/// phone receives is the store's latest.
pub(crate) fn publish(core: &Core, urls: HashMap<String, String>) -> Result<()> {
    {
        let mut published = core.state.repo_urls_published.lock();
        if published.as_ref() == Some(&urls) {
            return Ok(());
        }
        core.emit(EVENT, &urls)?;
        *published = Some(urls);
        #[cfg(test)]
        let forward_phones = crate::phones::phone_test_owns(core);
        #[cfg(not(test))]
        let forward_phones = true;
        if forward_phones {
            core.state
                .phone_feed
                .forward_repo_urls(&core.state.reader.lock())?;
        }
    }
    to_windows(core)
}

/// Held by `to_windows` from reading the maps to sending what they make.
static WINDOWS: parking_lot::Mutex<()> = parking_lot::Mutex::new(());

/// Sends windows `merged`, as from this host whatever changed: a link that
/// keeps only the newest copy of each event from each host then keeps one
/// map, the newest, and never sends it to a peer. Calls take turns, so a
/// map made before a peer's newer one arrived never goes out after the map
/// made from it.
pub(crate) fn to_windows(core: &Core) -> Result<()> {
    let turn = WINDOWS.lock();
    let reader = core.state.reader.lock();
    core.emit_from(&reader.host, EVENT, merged(core, &reader)?)?;
    drop(turn);
    Ok(())
}

/// The event that carries repository URLs. Of its frames, the one without a
/// `from` is `publish`'s map for peers, which windows never take.
pub(crate) const EVENT: &str = "river-pilot-repo-urls";

/// The repository URL of every thread a window shows, each from the daemon
/// that owns it as `store`'s rows name that owner: this daemon's own, and a
/// linked peer's from the map that peer sent. An older peer's map also holds
/// its lookups for the paths of the threads it holds replicas of and, in a
/// snapshot, copies of every map it merged, which can be stale. A peer's
/// entry counts for a thread that peer owns, or one this store does not
/// hold yet, whose row can arrive after its URL.
pub fn merged(core: &Core, store: &Store) -> Result<Value> {
    let theirs: Vec<(String, Value)> = core
        .state
        .peers
        .all()
        .into_iter()
        .map(|peer| (peer.host.clone(), peer.repo_urls.lock().clone()))
        .collect();
    let owners = store.thread_hosts()?;
    let mut all = serde_json::Map::new();
    for (host, urls) in theirs {
        let Value::Object(urls) = urls else {
            continue;
        };
        all.extend(
            urls.into_iter()
                .filter(|(id, _)| owners.get(id).is_none_or(|owner| *owner == host)),
        );
    }
    all.extend(
        store
            .repo_urls()?
            .into_iter()
            .map(|(id, url)| (id, Value::String(url))),
    );
    Ok(Value::Object(all))
}

/// The repository URL of `id`'s workspace from the host that owns `id`: this
/// daemon's local cache when `id` is local, or the owning peer's advertised
/// map when `id` is a replica. Returns `None` when a peer-owned thread's owner
/// is offline or has not advertised a URL for `id`, never falling back to a
/// local filesystem-path cache lookup.
pub fn for_thread(core: &Core, store: &Store, id: &str) -> Result<Option<String>> {
    let thread = store.thread(id)?;
    if thread.host.is_empty() || thread.host == store.host {
        return store.repo_url(id);
    }
    Ok(core.state.peers.get(&thread.host).and_then(|peer| {
        peer.repo_urls
            .lock()
            .get(id)
            .and_then(|value| value.as_str())
            .map(str::to_owned)
    }))
}

/// Looks up each workspace's repository without the store lock, then records
/// every result in one transaction and publishes the URLs once.
async fn resolve(
    core: &Core,
    cwds: Vec<String>,
    existing: HashMap<String, CachedRepo>,
    before: HashMap<String, String>,
) -> Result<()> {
    let lookups: Vec<_> = futures_util::stream::iter(cwds)
        .map(|cwd| {
            let prior = existing.get(&cwd).cloned();
            async move {
                let result = lookup(&cwd, prior.as_ref()).await;
                (cwd, result)
            }
        })
        .buffer_unordered(LOOKUPS)
        .collect()
        .await;
    let urls = {
        let mut store = core.state.store.lock();
        store.record_resolved_lookups(&lookups)?;
        Some(store.repo_urls()?).filter(|urls| *urls != before)
    };
    if let Some(urls) = urls {
        publish(core, urls)?;
    }
    for (cwd, result) in &lookups {
        if let Err(error) = result {
            tracing::debug!(%cwd, error = format!("{error:#}"), "resolving workspace GitHub repository");
        }
    }
    Ok(())
}

#[cfg(test)]
pub(crate) async fn lookup_for_test(cwd: &str) -> Result<String> {
    lookup(cwd, None).await.map(|resolved| resolved.url)
}

#[cfg(test)]
pub(crate) async fn lookup_with_for_test<Q, F, Fut>(
    cwd: &str,
    existing: Option<&CachedRepo>,
    cache: &CanonicalCache,
    quota_paused: Q,
    gh_view: F,
) -> Result<String>
where
    Q: Fn() -> bool,
    F: FnOnce(String, Option<String>) -> Fut,
    Fut: std::future::Future<Output = Result<String>>,
{
    let operation = Operation::new();
    lookup_with(
        &operation,
        cwd,
        existing,
        cache,
        quota_paused,
        |_, dir, repo| gh_view(dir.to_owned(), repo),
    )
    .await
    .map(|resolved| resolved.url)
}

async fn lookup(cwd: &str, existing: Option<&CachedRepo>) -> Result<ResolvedRepo> {
    let operation = Operation::new();
    lookup_with(
        &operation,
        cwd,
        existing,
        &CANONICAL_REPOS,
        || crate::pr_poller::pollers().quota_paused(),
        |operation, dir, repo| async move {
            match repo {
                Some(slug) => {
                    crate::workflow::gh(operation, dir, &["repo", "view", &slug, "--json", "url"])
                        .await
                }
                None => {
                    crate::workflow::gh(operation, dir, &["repo", "view", "--json", "url"]).await
                }
            }
        },
    )
    .await
}

async fn lookup_with<'a, Q, F, Fut>(
    operation: &'a Operation,
    cwd: &'a str,
    existing: Option<&CachedRepo>,
    cache: &CanonicalCache,
    quota_paused: Q,
    gh_view: F,
) -> Result<ResolvedRepo>
where
    Q: Fn() -> bool,
    F: FnOnce(&'a Operation, &'a str, Option<String>) -> Fut,
    Fut: std::future::Future<Output = Result<String>>,
{
    ensure!(
        tokio::fs::try_exists(cwd)
            .await
            .with_context(|| format!("Checking workspace directory {cwd}"))?,
        "Workspace directory {cwd} no longer exists"
    );
    let _permit = tokio::time::timeout(Duration::from_secs(30), REFRESHES.acquire())
        .await
        .context("Waiting for a workspace repository refresh slot timed out")??;
    if let Some(reason) = crate::git::checkout_risky_git_config_reason(Path::new(cwd), false).await
    {
        bail!("{reason}");
    }
    match lookup_via_git_remote(operation, cwd).await {
        Ok(remote_url) => {
            match cache
                .canonicalize(operation, cwd, &remote_url, &quota_paused, gh_view)
                .await
            {
                Canonical::Resolved(url) => Ok(ResolvedRepo {
                    url,
                    remote_url: Some(remote_url),
                }),
                Canonical::Skipped => {
                    // Preserve an already-cached canonical URL (for example after a
                    // repository transfer) unless the workspace's local remote changed.
                    if let Some(cached) = existing
                        && let Some(url) = &cached.url
                        && cached
                            .remote_url
                            .as_deref()
                            .is_none_or(|prev| prev == remote_url)
                    {
                        return Ok(ResolvedRepo {
                            url: url.clone(),
                            remote_url: cached.remote_url.clone(),
                        });
                    }
                    Ok(ResolvedRepo {
                        url: remote_url.clone(),
                        remote_url: Some(remote_url),
                    })
                }
            }
        }
        Err(remote_err) => {
            // Recheck quota right before invoking `gh` (after semaphore wait and git inspection).
            if quota_paused() {
                return Err(remote_err)
                    .context("GitHub GraphQL quota is low; skipped gh repo view fallback");
            }
            let output = gh_view(operation, cwd, None).await.with_context(|| {
                format!("Falling back to gh after local remote lookup failed ({remote_err:#})")
            })?;
            Ok(ResolvedRepo {
                url: parse_github_repo_url(&output)?,
                remote_url: None,
            })
        }
    }
}

fn parse_github_repo_url(output: &str) -> Result<String> {
    let repo: Value =
        serde_json::from_str(output).context("Decoding workspace GitHub repository")?;
    let url = repo["url"]
        .as_str()
        .context("GitHub repository URL missing")?
        .trim_end_matches('/');
    let path = url
        .strip_prefix("https://github.com/")
        .context("Workspace repository is not on github.com")?;
    ensure!(
        path.split('/').count() == 2
            && path.split('/').all(|part| !part.is_empty()
                && part
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))),
        "Invalid GitHub repository URL: {url}"
    );
    Ok(url.to_owned())
}

/// Reads any `remote.<name>.gh-resolved` selection written by `gh repo set-default`.
/// Returns `Ok(None)` when no `gh-resolved` config exists, `Ok(Some(remote))` when
/// exactly one remote is marked `base` (with any other remotes marked `other`), or
/// `Err` when the config uses a form that `gh` must interpret.
async fn gh_default_remote(operation: &Operation, cwd: &str) -> Result<Option<String>> {
    let Ok(raw) = crate::git::run_inspect(
        &crate::machine::Machine,
        operation,
        cwd,
        &[
            "config",
            "--null",
            "--get-regexp",
            r"^remote\..*\.gh-resolved$",
        ],
    )
    .await
    else {
        return Ok(None);
    };
    parse_gh_resolved(&raw)
}

fn parse_gh_resolved(raw: &str) -> Result<Option<String>> {
    let mut entries = HashMap::new();
    for record in raw.split('\0').filter(|entry| !entry.is_empty()) {
        let Some((key, value)) = record.split_once('\n') else {
            bail!("Malformed git gh-resolved entry");
        };
        let Some(remote) = key
            .strip_prefix("remote.")
            .and_then(|rest| rest.strip_suffix(".gh-resolved"))
            .filter(|name| !name.is_empty())
        else {
            bail!("Unexpected git gh-resolved key: {key}");
        };
        entries.insert(remote.to_owned(), value.trim().to_owned());
    }
    if entries.is_empty() {
        return Ok(None);
    }
    let mut base = None;
    for (remote, value) in entries {
        if value == "other" {
            continue;
        }
        if value != "base" {
            bail!("Non-base gh-resolved setting on remote {remote}: {value}");
        }
        if base.replace(remote).is_some() {
            bail!("Multiple remotes marked gh-resolved=base");
        }
    }
    match base {
        Some(remote) => Ok(Some(remote)),
        None => bail!("gh-resolved configured without a base remote"),
    }
}

async fn resolve_remote(operation: &Operation, cwd: &str, remote_name: &str) -> Result<String> {
    let remote = crate::git::run_inspect(
        &crate::machine::Machine,
        operation,
        cwd,
        &["remote", "get-url", "--", remote_name],
    )
    .await
    .with_context(|| format!("Reading git {remote_name} remote"))?;
    let cleaned = crate::credentials::repository(&remote)
        .with_context(|| format!("Workspace {remote_name} remote is not a repository URL"))?;
    crate::github_files::repository(&cleaned)
        .with_context(|| format!("Workspace {remote_name} remote is not on github.com"))
}

pub(crate) async fn lookup_via_git_remote(operation: &Operation, cwd: &str) -> Result<String> {
    if let Some(remote_name) = gh_default_remote(operation, cwd).await? {
        return resolve_remote(operation, cwd, &remote_name).await;
    }
    let remotes_raw =
        crate::git::run_inspect(&crate::machine::Machine, operation, cwd, &["remote"])
            .await
            .context("Listing git remotes")?;
    let remotes: std::collections::HashSet<&str> = remotes_raw
        .lines()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .collect();
    for candidate in ["upstream", "github", "origin"] {
        if remotes.contains(candidate) {
            return resolve_remote(operation, cwd, candidate).await;
        }
    }
    bail!("No GitHub git remote found")
}
