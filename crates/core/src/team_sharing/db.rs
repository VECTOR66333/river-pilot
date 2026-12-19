//! Sidecar SQLite store (`<root>/team-sharing.sqlite`) for core team sharing.
//! Disjoint from `threads.sqlite` and downstream `team.sqlite`.

use std::{
    collections::BTreeSet,
    path::{Path, PathBuf},
    time::Duration,
};

use anyhow::{Context, Result, bail, ensure};
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, ToSql, Transaction, TransactionBehavior, params,
};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tracing::warn;
use uuid::Uuid;

pub const DB_FILE: &str = "team-sharing.sqlite";
pub const SCHEMA_VERSION: i64 = 2;
pub const DB_SIDECARS: [&str; 3] = [
    DB_FILE,
    "team-sharing.sqlite-wal",
    "team-sharing.sqlite-shm",
];

const META_SHARE_SET_VERSION: &str = "share_set_version";
const META_APPLIED_VERSION: &str = "applied_version";
const META_HOST_ID: &str = "host_id";

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS team_shares(id TEXT PRIMARY KEY,target_kind TEXT NOT NULL CHECK(target_kind IN ('thread','warp')),target_id TEXT NOT NULL,host_ids_json TEXT NOT NULL,audience_kind TEXT NOT NULL CHECK(audience_kind IN ('org','emails','peers')),permission TEXT NOT NULL CHECK(permission IN ('read','write')),writes_paused INTEGER NOT NULL DEFAULT 0 CHECK(writes_paused IN (0,1)),version INTEGER NOT NULL,created_at_ms INTEGER NOT NULL,updated_at_ms INTEGER NOT NULL,UNIQUE(target_kind,target_id));
CREATE TABLE IF NOT EXISTS team_share_acl(share_id TEXT NOT NULL REFERENCES team_shares(id) ON DELETE CASCADE,recipient_kind TEXT NOT NULL CHECK(recipient_kind IN ('email','peer')),recipient_id TEXT NOT NULL,PRIMARY KEY(share_id,recipient_kind,recipient_id));
CREATE INDEX IF NOT EXISTS team_share_acl_recipient ON team_share_acl(recipient_kind,recipient_id);
CREATE TABLE IF NOT EXISTS team_share_revocations(target_kind TEXT NOT NULL CHECK(target_kind IN ('thread','warp')),target_id TEXT NOT NULL,revoked_version INTEGER NOT NULL,revoked_at_ms INTEGER NOT NULL,PRIMARY KEY(target_kind,target_id));
CREATE TABLE IF NOT EXISTS team_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS remote_routes(namespace TEXT NOT NULL,root_share_id TEXT NOT NULL,version INTEGER NOT NULL,object_kind TEXT NOT NULL,object_id TEXT NOT NULL,owner_id TEXT NOT NULL,host_id TEXT NOT NULL,expires_at_ms INTEGER NOT NULL,PRIMARY KEY(namespace,root_share_id,object_kind,object_id));
CREATE INDEX IF NOT EXISTS remote_routes_object ON remote_routes(object_kind,object_id);
CREATE INDEX IF NOT EXISTS remote_routes_expires ON remote_routes(expires_at_ms);
CREATE TABLE IF NOT EXISTS remote_request_routes(request_id TEXT PRIMARY KEY,peer_id TEXT NOT NULL,caller_thread_id TEXT NOT NULL,share_id TEXT NOT NULL,deadline_ms INTEGER NOT NULL,state TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS remote_request_routes_caller ON remote_request_routes(caller_thread_id);
CREATE INDEX IF NOT EXISTS remote_request_routes_share ON remote_request_routes(share_id);
CREATE TABLE IF NOT EXISTS team_reply_outbox(request_id TEXT PRIMARY KEY,peer_id TEXT NOT NULL,payload_json TEXT NOT NULL,attempts INTEGER NOT NULL DEFAULT 0,next_retry_ms INTEGER NOT NULL,deadline_ms INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS team_reply_outbox_retry ON team_reply_outbox(next_retry_ms);
CREATE TABLE IF NOT EXISTS share_activity(share_id TEXT PRIMARY KEY,last_read_at_ms INTEGER,last_request_at_ms INTEGER,last_request_peer TEXT);
";

const STALE_SHARE: &str = "Team share changed or was revoked while awaiting approval";
pub(crate) type ExpVer<'a> = Option<Option<(&'a str, i64)>>;
type OptShare = Result<Option<TeamShare>>;

const SHARE_JSON_SQL: &str = "SELECT json_object('id',id,'targetKind',target_kind,'targetId',target_id,'hostIds',json(host_ids_json),'audienceKind',audience_kind,'permission',permission,'writesPaused',json(CASE WHEN writes_paused!=0 THEN 'true' ELSE 'false' END),'version',version,'createdAtMs',created_at_ms,'updatedAtMs',updated_at_ms,'acl',json((SELECT json_group_array(json_object('kind',recipient_kind,'id',recipient_id)) FROM team_share_acl WHERE share_id=team_shares.id))) FROM team_shares";

macro_rules! sql_enum {
    ($name:ident { $($(#[$meta:meta])* $variant:ident => $str:literal),+ $(,)? }) => {
        #[derive(Clone, Copy, Debug, Deserialize, Serialize, JsonSchema, PartialEq, Eq, PartialOrd, Ord, Hash)]
        #[serde(rename_all = "snake_case")]
        pub enum $name { $($(#[$meta])* $variant),+ }
        impl $name {
            pub fn as_str(self) -> &'static str { match self { $(Self::$variant => $str),+ } }
            pub fn parse(raw: &str) -> Result<Self> {
                match raw { $($str => Ok(Self::$variant),)+ other => bail!("Invalid {} {other:?}", stringify!($name)) }
            }
        }
    };
}

sql_enum!(ShareTargetKind { Thread => "thread", Warp => "warp" });
sql_enum!(AudienceKind { #[serde(alias = "company")] Org => "org", Emails => "emails", Peers => "peers" });
sql_enum!(SharePermission { Read => "read", Write => "write" });
sql_enum!(RecipientKind { Email => "email", Peer => "peer" });

#[derive(Clone, Debug, Deserialize, Serialize, JsonSchema, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "camelCase")]
pub struct AclRecipient {
    pub kind: RecipientKind,
    pub id: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TeamShare {
    pub id: String,
    pub target_kind: ShareTargetKind,
    pub target_id: String,
    pub host_ids: Vec<String>,
    pub audience_kind: AudienceKind,
    pub permission: SharePermission,
    pub writes_paused: bool,
    pub version: i64,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub acl: Vec<AclRecipient>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpsertShareInput {
    pub id: Option<String>,
    pub target_kind: ShareTargetKind,
    pub target_id: String,
    #[serde(default)]
    pub host_ids: Vec<String>,
    pub audience_kind: AudienceKind,
    #[serde(default = "default_share_read")]
    pub permission: SharePermission,
    #[serde(default)]
    pub writes_paused: bool,
    #[serde(default)]
    pub acl: Vec<AclRecipient>,
}

fn default_share_read() -> SharePermission {
    SharePermission::Read
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ShareRevocation {
    pub target_kind: ShareTargetKind,
    pub target_id: String,
    pub revoked_version: i64,
    pub revoked_at_ms: i64,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RemoteRoute {
    pub namespace: String,
    pub root_share_id: String,
    pub version: i64,
    pub object_kind: String,
    pub object_id: String,
    pub owner_id: String,
    pub host_id: String,
    pub expires_at_ms: i64,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RemoteRequestRoute {
    pub request_id: String,
    pub peer_id: String,
    pub caller_thread_id: String,
    pub share_id: String,
    pub deadline_ms: i64,
    pub state: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TeamReplyOutboxEntry {
    pub request_id: String,
    pub peer_id: String,
    pub payload_json: String,
    pub attempts: i64,
    pub next_retry_ms: i64,
    pub deadline_ms: i64,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ShareActivity {
    pub share_id: String,
    pub last_read_at_ms: Option<i64>,
    pub last_request_at_ms: Option<i64>,
    pub last_request_peer: Option<String>,
}

pub struct TeamSharingDb {
    conn: Connection,
}

pub fn db_path(root: &Path) -> PathBuf {
    root.join(DB_FILE)
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn open_conn(path: &Path, flags: OpenFlags) -> Result<Connection> {
    let conn = Connection::open_with_flags(path, flags)
        .with_context(|| format!("opening {}", path.display()))?;
    conn.busy_timeout(Duration::from_secs(5))?;
    let ver: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    ensure!(ver <= SCHEMA_VERSION, "Unsupported team-sharing DB v{ver}");
    if !flags.contains(OpenFlags::SQLITE_OPEN_READ_ONLY) {
        conn.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL;",
        )?;
        conn.execute_batch(SCHEMA)?;
        if ver < SCHEMA_VERSION {
            conn.execute_batch(&format!("PRAGMA user_version={SCHEMA_VERSION};"))?;
        }
    }
    Ok(conn)
}

fn query_json<T: DeserializeOwned>(
    conn: &Connection,
    sql: &str,
    args: &[&dyn ToSql],
) -> Result<Vec<T>> {
    let mut stmt = conn.prepare(sql)?;
    let rows: Vec<String> = stmt
        .query_map(args, |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    rows.into_iter()
        .map(|raw| Ok(serde_json::from_str(&raw)?))
        .collect()
}

fn read_meta(conn: &Connection, key: &str) -> Result<Option<String>> {
    Ok(conn
        .query_row("SELECT value FROM team_meta WHERE key=?1", [key], |r| {
            r.get(0)
        })
        .optional()?)
}

fn write_meta(conn: &Connection, key: &str, value: &str) -> Result<()> {
    conn.execute(
        "INSERT OR REPLACE INTO team_meta(key,value) VALUES(?1,?2)",
        params![key, value],
    )?;
    Ok(())
}

fn insert_routes_conn(conn: &Connection, routes: &[RemoteRoute]) -> Result<()> {
    let mut stmt = conn.prepare_cached(
        "INSERT OR REPLACE INTO remote_routes(namespace,root_share_id,version,object_kind,object_id,owner_id,host_id,expires_at_ms) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
    )?;
    for r in routes {
        stmt.execute(params![
            &r.namespace,
            &r.root_share_id,
            r.version,
            &r.object_kind,
            &r.object_id,
            &r.owner_id,
            &r.host_id,
            r.expires_at_ms
        ])?;
    }
    Ok(())
}

fn bump_version(conn: &Connection) -> Result<i64> {
    let max_existing: i64 = conn.query_row(
        "SELECT max(coalesce((SELECT max(version) FROM team_shares),0), coalesce((SELECT max(revoked_version) FROM team_share_revocations),0))",
        [],
        |r| r.get(0),
    )?;
    let meta = read_meta(conn, META_SHARE_SET_VERSION)?
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(0);
    let next = meta.max(max_existing).saturating_add(1);
    write_meta(conn, META_SHARE_SET_VERSION, &next.to_string())?;
    Ok(next)
}

fn normalize_acl(audience: AudienceKind, raw: Vec<AclRecipient>) -> Result<Vec<AclRecipient>> {
    let mut out = BTreeSet::new();
    for entry in raw {
        let id = match entry.kind {
            RecipientKind::Email => entry.id.trim().to_ascii_lowercase(),
            RecipientKind::Peer => entry.id.trim().to_owned(),
        };
        let valid = !id.is_empty()
            && !id.chars().any(char::is_whitespace)
            && (entry.kind == RecipientKind::Peer || id.contains('@'));
        ensure!(valid, "Invalid team share recipient {:?}", entry.id);
        ensure!(
            matches!(
                (audience, entry.kind),
                (AudienceKind::Emails, RecipientKind::Email)
                    | (AudienceKind::Peers, RecipientKind::Peer)
            ),
            "ACL kind {:?} incompatible with audience {:?}",
            entry.kind,
            audience
        );
        out.insert(AclRecipient {
            kind: entry.kind,
            id,
        });
    }
    ensure!(
        audience == AudienceKind::Org || !out.is_empty(),
        "Audience {audience:?} requires at least one ACL recipient"
    );
    Ok(out.into_iter().collect())
}

pub(crate) fn normalize_host_ids(raw: Vec<String>) -> Result<Vec<String>> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for id in raw {
        let trimmed = id.trim().to_owned();
        ensure!(
            !trimmed.is_empty() && !trimmed.chars().any(char::is_whitespace),
            "Invalid team share host_id {id:?}"
        );
        if seen.insert(trimmed.clone()) {
            out.push(trimmed);
        }
    }
    ensure!(!out.is_empty(), "Team share requires at least one host_id");
    Ok(out)
}

pub(crate) fn remove_sidecars(root: &Path) -> Result<()> {
    if !root.exists() {
        return Ok(());
    }
    let owned = crate::reset_fs::Owned::resolve(root, crate::reset_fs::home().as_deref())?;
    for name in DB_SIDECARS {
        crate::reset_fs::remove_owned(&owned, &root.join(name))?;
    }
    Ok(())
}

/// Removes stale `<root>/team-sharing.sqlite` if its recorded `host_id` differs.
/// Opens read-only so startup never mutates an off-by-default sidecar.
pub fn reconcile_host_identity(root: &Path, host_id: &str) -> Result<bool> {
    let _g = super::rpcs::lock_share_mutations();
    reconcile_host_identity_unlocked(root, host_id)
}

fn reconcile_host_identity_unlocked(root: &Path, host_id: &str) -> Result<bool> {
    let peers_wiped = super::reconcile_peers_host_identity(root, host_id)?;
    let path = db_path(root);
    if !path.exists() {
        return Ok(peers_wiped);
    }
    let mismatch = {
        let conn = open_conn(
            &path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        let has_meta: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='team_meta')",
            [],
            |r| r.get(0),
        )?;
        has_meta && read_meta(&conn, META_HOST_ID)?.is_some_and(|recorded| recorded != host_id)
    };
    if mismatch {
        remove_sidecars(root)?;
        super::sync_active_shares_fence_at(root)?;
        return Ok(true);
    }
    Ok(peers_wiped)
}

impl TeamSharingDb {
    pub fn open(root: &Path, host_id: &str) -> Result<Self> {
        ensure!(!host_id.trim().is_empty(), "host_id must not be empty");
        if let Err(err) = reconcile_host_identity_unlocked(root, host_id) {
            warn!(error = %format!("{err:#}"), "read-only host identity check failed; falling back to read-write check");
        }
        let path = db_path(root);
        let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let mut conn = open_conn(&path, flags)?;
        if read_meta(&conn, META_HOST_ID)?.is_some_and(|recorded| recorded != host_id) {
            drop(conn);
            remove_sidecars(root)?;
            super::sync_active_shares_fence_at(root)?;
            conn = open_conn(&path, flags)?;
        }
        for name in DB_SIDECARS {
            let sidecar = root.join(name);
            if sidecar.exists()
                && let Err(err) = crate::iroh_key::exclude_from_backups(&sidecar)
            {
                warn!(path = %sidecar.display(), error = %format!("{err:#}"), "could not exclude team-sharing sidecar from backups");
            }
        }
        if read_meta(&conn, META_HOST_ID)?.is_none() {
            write_meta(&conn, META_HOST_ID, host_id)?;
        }
        Ok(Self { conn })
    }

    pub fn open_if_exists(root: &Path) -> Result<Option<Self>> {
        let path = db_path(root);
        if !path.exists() {
            return Ok(None);
        }
        Ok(Some(Self {
            conn: open_conn(
                &path,
                OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )?,
        }))
    }

    /// Opens an existing sidecar read-only (`SQLITE_OPEN_READ_ONLY`) so
    /// external read paths never take write locks or mutate WAL state.
    pub fn open_if_exists_read_only(root: &Path) -> Result<Option<Self>> {
        let path = db_path(root);
        if !path.exists() {
            return Ok(None);
        }
        Ok(Some(Self {
            conn: open_conn(
                &path,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )?,
        }))
    }

    fn write_tx(&mut self) -> Result<Transaction<'_>> {
        Ok(self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?)
    }

    pub(crate) fn durable<T>(&mut self, f: impl FnOnce(&mut Self) -> Result<T>) -> Result<T> {
        #[cfg(target_os = "macos")]
        let _ = self.conn.pragma_update(None, "fullfsync", true);
        self.conn.pragma_update(None, "synchronous", "FULL")?;
        let q = "PRAGMA wal_checkpoint(TRUNCATE);";
        let r = f(self).and_then(|v| {
            self.conn.execute_batch(q)?;
            Ok(v)
        });
        let _ = self.conn.pragma_update(None, "synchronous", "NORMAL");
        #[cfg(target_os = "macos")]
        let _ = self.conn.pragma_update(None, "fullfsync", false);
        r
    }

    fn query_one<T: DeserializeOwned>(&self, sql: &str, args: &[&dyn ToSql]) -> Result<Option<T>> {
        Ok(query_json(&self.conn, sql, args)?.pop())
    }

    pub fn host_id(&self) -> Result<Option<String>> {
        read_meta(&self.conn, META_HOST_ID)
    }

    pub fn share_set_version(&self) -> Result<i64> {
        Ok(read_meta(&self.conn, META_SHARE_SET_VERSION)?
            .and_then(|s| s.parse().ok())
            .unwrap_or(0))
    }

    pub fn applied_version(&self) -> Result<i64> {
        Ok(read_meta(&self.conn, META_APPLIED_VERSION)?
            .and_then(|s| s.parse().ok())
            .unwrap_or(0))
    }

    pub fn set_applied_version(&mut self, version: i64) -> Result<()> {
        self.conn.execute(
            "INSERT INTO team_meta(key, value) VALUES(?1, CAST(?2 AS TEXT))
             ON CONFLICT(key) DO UPDATE SET value = CAST(max(CAST(value AS INTEGER), ?2) AS TEXT)",
            params![META_APPLIED_VERSION, version],
        )?;
        Ok(())
    }

    pub fn has_any_shares(&self) -> Result<bool> {
        Ok(self
            .conn
            .query_row("SELECT EXISTS(SELECT 1 FROM team_shares)", [], |r| r.get(0))?)
    }

    fn query_shares(&self, sql: &str, args: &[&dyn ToSql]) -> Result<Vec<TeamShare>> {
        let mut shares: Vec<TeamShare> = query_json(&self.conn, sql, args)?;
        for share in &mut shares {
            share.acl.sort();
        }
        Ok(shares)
    }

    pub fn get_share(&self, share_id: &str) -> Result<Option<TeamShare>> {
        Ok(self
            .query_shares(&format!("{SHARE_JSON_SQL} WHERE id=?1"), &[&share_id])?
            .pop())
    }

    pub fn get_share_by_target(
        &self,
        kind: ShareTargetKind,
        target_id: &str,
    ) -> Result<Option<TeamShare>> {
        let k = kind.as_str();
        Ok(self
            .query_shares(
                &format!("{SHARE_JSON_SQL} WHERE target_kind=?1 AND target_id=?2"),
                &[&k, &target_id],
            )?
            .pop())
    }

    pub fn list_shares(&self) -> Result<Vec<TeamShare>> {
        self.query_shares(
            &format!("{SHARE_JSON_SQL} ORDER BY created_at_ms ASC, id ASC"),
            &[],
        )
    }

    pub fn upsert_share(&mut self, input: UpsertShareInput) -> Result<TeamShare> {
        self.upsert_if(input, None)
    }
    pub(crate) fn upsert_if(&mut self, i: UpsertShareInput, exp: ExpVer<'_>) -> Result<TeamShare> {
        let target_id = i.target_id.trim().to_owned();
        ensure!(!target_id.is_empty(), "target_id must not be empty");
        let host_ids_json = serde_json::to_string(&normalize_host_ids(i.host_ids)?)?;
        let acl = normalize_acl(i.audience_kind, i.acl)?;
        let (now, tx) = (now_ms(), self.write_tx()?);
        let q = "SELECT id,version,created_at_ms FROM team_shares WHERE target_kind=?1 AND target_id=?2";
        let cur: Option<(String, i64, i64)> = tx
            .query_row(q, params![i.target_kind.as_str(), &target_id], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .optional()?;
        if let Some(exp) = exp {
            let got = cur.as_ref().map(|(id, v, _)| (id.as_str(), *v));
            ensure!(got == exp, "{STALE_SHARE}");
        }
        let def = || (i.id.unwrap_or_else(|| Uuid::new_v4().to_string()), now);
        let (id, created_at_ms) = cur.map(|(id, _, ts)| (id, ts)).unwrap_or_else(def);
        let version = bump_version(&tx)?;
        tx.execute(
            "INSERT INTO team_shares(id,target_kind,target_id,host_ids_json,audience_kind,permission,writes_paused,version,created_at_ms,updated_at_ms) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10) ON CONFLICT(target_kind,target_id) DO UPDATE SET host_ids_json=excluded.host_ids_json,audience_kind=excluded.audience_kind,permission=excluded.permission,writes_paused=excluded.writes_paused,version=excluded.version,updated_at_ms=excluded.updated_at_ms",
            params![&id, i.target_kind.as_str(), &target_id, &host_ids_json, i.audience_kind.as_str(), i.permission.as_str(), i64::from(i.writes_paused), version, created_at_ms, now],
        )?;
        tx.execute("DELETE FROM team_share_acl WHERE share_id=?1", [&id])?;
        let acl_q =
            "INSERT INTO team_share_acl(share_id,recipient_kind,recipient_id) VALUES(?1,?2,?3)";
        for r in &acl {
            tx.execute(acl_q, params![&id, r.kind.as_str(), &r.id])?;
        }
        let del_r = "DELETE FROM team_share_revocations WHERE target_kind=?1 AND target_id=?2";
        tx.execute(del_r, params![i.target_kind.as_str(), &target_id])?;
        tx.commit()?;
        self.get_share(&id)?.context("upserted team share missing")
    }

    pub fn set_writes_paused(&mut self, share_id: &str, paused: bool) -> Result<Option<TeamShare>> {
        self.pause_if(share_id, paused, None)
    }
    pub(crate) fn pause_if(&mut self, id: &str, p: bool, exp: Option<i64>) -> OptShare {
        let tx = self.write_tx()?;
        let cur: Option<i64> = tx
            .query_row("SELECT version FROM team_shares WHERE id=?1", [id], |r| {
                r.get(0)
            })
            .optional()?;
        ensure!(exp.is_none_or(|e| cur == Some(e)), "{STALE_SHARE}");
        if cur.is_none() {
            return Ok(None);
        }
        let ver = bump_version(&tx)?;
        let q = "UPDATE team_shares SET writes_paused=?2,version=?3,updated_at_ms=?4 WHERE id=?1";
        tx.execute(q, params![id, i64::from(p), ver, now_ms()])?;
        tx.commit()?;
        self.get_share(id)
    }

    fn revoke_row(tx: &Transaction<'_>, sid: &str, kind: &str, tid: &str) -> Result<(i64, i64)> {
        let (ver, at) = (bump_version(tx)?, now_ms());
        tx.execute("DELETE FROM team_shares WHERE id=?1", [sid])?;
        tx.execute("DELETE FROM share_activity WHERE share_id=?1", [sid])?;
        tx.execute(
            "INSERT OR REPLACE INTO team_share_revocations(target_kind,target_id,revoked_version,revoked_at_ms) VALUES(?1,?2,?3,?4)",
            params![kind, tid, ver, at],
        )?;
        Ok((ver, at))
    }

    /// Unconditionally revokes `share_id`, cascading ACL deletion and bumping `share_set_version`.
    pub fn revoke_share(&mut self, share_id: &str) -> Result<Option<ShareRevocation>> {
        self.durable(|db| {
            let tx = db.write_tx()?;
            let q = "SELECT target_kind,target_id FROM team_shares WHERE id=?1";
            let row: Option<(String, String)> = tx
                .query_row(q, [share_id], |r| Ok((r.get(0)?, r.get(1)?)))
                .optional()?;
            let Some((kind_raw, target_id)) = row else {
                return Ok(None);
            };
            let target_kind = ShareTargetKind::parse(&kind_raw)?;
            let (revoked_version, revoked_at_ms) =
                Self::revoke_row(&tx, share_id, &kind_raw, &target_id)?;
            tx.commit()?;
            Ok(Some(ShareRevocation {
                target_kind,
                target_id,
                revoked_version,
                revoked_at_ms,
            }))
        })
    }

    pub fn revoke_by_target(
        &mut self,
        kind: ShareTargetKind,
        target_id: &str,
    ) -> Result<Option<ShareRevocation>> {
        let id: Option<String> = self
            .conn
            .query_row(
                "SELECT id FROM team_shares WHERE target_kind=?1 AND target_id=?2",
                params![kind.as_str(), target_id],
                |r| r.get(0),
            )
            .optional()?;
        match id {
            Some(id) => self.revoke_share(&id),
            None => Ok(None),
        }
    }

    pub fn get_revocation(
        &self,
        kind: ShareTargetKind,
        target_id: &str,
    ) -> Result<Option<ShareRevocation>> {
        let k = kind.as_str();
        self.query_one(
            "SELECT json_object('targetKind',target_kind,'targetId',target_id,'revokedVersion',revoked_version,'revokedAtMs',revoked_at_ms) FROM team_share_revocations WHERE target_kind=?1 AND target_id=?2",
            &[&k, &target_id],
        )
    }

    /// Lists every `(target_kind, target_id)` currently recorded in
    /// `team_share_revocations` so checkouts that were previously shared remain
    /// sandboxed for Git helper inspection even after a share is revoked.
    pub(crate) fn list_revoked_targets(&self) -> Result<Vec<(ShareTargetKind, String)>> {
        let mut stmt = self
            .conn
            .prepare("SELECT target_kind, target_id FROM team_share_revocations")?;
        let rows = stmt.query_map([], |row| {
            let kind: String = row.get(0)?;
            let id: String = row.get(1)?;
            Ok((kind, id))
        })?;
        let mut out = Vec::new();
        for row in rows {
            let (kind_raw, id) = row?;
            out.push((ShareTargetKind::parse(&kind_raw)?, id));
        }
        Ok(out)
    }

    pub fn replace_remote_routes_for_owner(
        &mut self,
        namespace: &str,
        owner_id: &str,
        routes: &[RemoteRoute],
        preserve_share_ids: &[String],
        preserve_unlisted_shares: bool,
        now_ms: i64,
    ) -> Result<()> {
        let tx = self.conn.transaction()?;
        tx.execute(
            "DELETE FROM remote_routes WHERE namespace=?1 AND owner_id=?2 AND expires_at_ms <= ?3",
            params![namespace, owner_id, now_ms],
        )?;
        let listed: BTreeSet<&str> = routes.iter().map(|r| r.root_share_id.as_str()).collect();
        let active: BTreeSet<&str> = listed
            .iter()
            .copied()
            .chain(preserve_share_ids.iter().map(String::as_str))
            .collect();
        let existing: Vec<(String, String)> = tx
            .prepare(
                "SELECT DISTINCT root_share_id, object_kind FROM remote_routes WHERE namespace=?1 AND owner_id=?2",
            )?
            .query_map(params![namespace, owner_id], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        for (sid, kind) in existing {
            if preserve_unlisted_shares && !listed.contains(sid.as_str()) {
                continue;
            }
            let drop_row = if kind == "brief" {
                !active.contains(sid.as_str())
            } else {
                !preserve_share_ids.contains(&sid)
            };
            if drop_row {
                tx.execute(
                    "DELETE FROM remote_routes WHERE namespace=?1 AND owner_id=?2 AND root_share_id=?3 AND object_kind=?4",
                    params![namespace, owner_id, sid, kind],
                )?;
            }
        }
        insert_routes_conn(&tx, routes)?;
        tx.commit()?;
        Ok(())
    }

    pub fn upsert_remote_routes_batch(&mut self, routes: &[RemoteRoute]) -> Result<()> {
        let tx = self.conn.transaction()?;
        insert_routes_conn(&tx, routes)?;
        tx.commit()?;
        Ok(())
    }

    pub fn delete_remote_routes_for_owner(
        &mut self,
        namespace: &str,
        owner_id: &str,
    ) -> Result<usize> {
        Ok(self.conn.execute(
            "DELETE FROM remote_routes WHERE namespace=?1 AND owner_id=?2",
            params![namespace, owner_id],
        )?)
    }

    pub fn delete_all_oss_remote_routes(&mut self) -> Result<usize> {
        Ok(self
            .conn
            .execute("DELETE FROM remote_routes WHERE namespace LIKE 'oss:%'", [])?)
    }

    pub fn remove_peer_acl_and_routes(&mut self, peer_id: &str) -> Result<bool> {
        let ns = super::oss_namespace(peer_id);
        let now = chrono::Utc::now().timestamp_millis();
        self.durable(|db| {
            let tx = db.write_tx()?;
            let affected: Vec<String> = tx
                .prepare("SELECT DISTINCT share_id FROM team_share_acl WHERE recipient_kind='peer' AND recipient_id=?1")?
                .query_map([peer_id], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?;
            let acl_removed = tx.execute(
                "DELETE FROM team_share_acl WHERE recipient_kind='peer' AND recipient_id=?1",
                [peer_id],
            )?;
            if !affected.is_empty() {
                let ver = bump_version(&tx)?;
                for sid in &affected {
                    tx.execute(
                        "UPDATE team_shares SET version=?1, updated_at_ms=?2 WHERE id=?3",
                        params![ver, now, sid],
                    )?;
                }
            }
            tx.execute("DELETE FROM remote_routes WHERE namespace=?1 AND owner_id=?2", params![ns, peer_id])?;
            tx.execute("DELETE FROM team_reply_outbox WHERE peer_id=?1", [peer_id])?;
            tx.execute("DELETE FROM remote_request_routes WHERE peer_id=?1", [peer_id])?;
            tx.commit()?;
            Ok(acl_removed > 0)
        })
    }

    pub fn upsert_remote_route(&mut self, r: &RemoteRoute) -> Result<()> {
        insert_routes_conn(&self.conn, std::slice::from_ref(r))
    }

    pub fn list_remote_routes(&self, namespace: &str) -> Result<Vec<RemoteRoute>> {
        query_json(
            &self.conn,
            "SELECT json_object('namespace',namespace,'rootShareId',root_share_id,'version',version,'objectKind',object_kind,'objectId',object_id,'ownerId',owner_id,'hostId',host_id,'expiresAtMs',expires_at_ms) FROM remote_routes WHERE namespace=?1 ORDER BY root_share_id,object_kind,object_id",
            &[&namespace],
        )
    }

    pub fn list_remote_routes_for_object(
        &self,
        namespace: &str,
        object_kind: &str,
        object_id: &str,
        now: i64,
    ) -> Result<Vec<RemoteRoute>> {
        query_json(
            &self.conn,
            "SELECT json_object('namespace',namespace,'rootShareId',root_share_id,'version',version,'objectKind',object_kind,'objectId',object_id,'ownerId',owner_id,'hostId',host_id,'expiresAtMs',expires_at_ms) FROM remote_routes WHERE namespace=?1 AND object_kind=?2 AND object_id=?3 AND expires_at_ms>?4 ORDER BY version DESC, root_share_id ASC",
            &[&namespace, &object_kind, &object_id, &now],
        )
    }

    pub fn list_active_remote_routes(&self, namespace: &str, now: i64) -> Result<Vec<RemoteRoute>> {
        query_json(
            &self.conn,
            "SELECT json_object('namespace',namespace,'rootShareId',root_share_id,'version',version,'objectKind',object_kind,'objectId',object_id,'ownerId',owner_id,'hostId',host_id,'expiresAtMs',expires_at_ms) FROM remote_routes WHERE namespace=?1 AND expires_at_ms>?2 ORDER BY version DESC, root_share_id ASC, object_kind ASC, object_id ASC",
            &[&namespace, &now],
        )
    }

    pub fn active_remote_routes(&self, k: &str, id: &str, now: i64) -> Result<Vec<RemoteRoute>> {
        const SQL: &str = "SELECT json_object('namespace',namespace,'rootShareId',root_share_id,'version',version,'objectKind',object_kind,'objectId',object_id,'ownerId',owner_id,'hostId',host_id,'expiresAtMs',expires_at_ms) FROM remote_routes WHERE object_kind=?1 AND object_id=?2 AND expires_at_ms>?3 ORDER BY version DESC, root_share_id ASC";
        query_json(&self.conn, SQL, &[&k, &id, &now])
    }

    pub fn prune_expired_routes(&mut self, now: i64) -> Result<usize> {
        Ok(self
            .conn
            .execute("DELETE FROM remote_routes WHERE expires_at_ms<=?1", [now])?)
    }

    pub fn upsert_request_route(&mut self, r: &RemoteRequestRoute) -> Result<()> {
        self.conn.execute(
            "INSERT OR REPLACE INTO remote_request_routes(request_id,peer_id,caller_thread_id,share_id,deadline_ms,state) VALUES(?1,?2,?3,?4,?5,?6)",
            params![&r.request_id, &r.peer_id, &r.caller_thread_id, &r.share_id, r.deadline_ms, &r.state],
        )?;
        Ok(())
    }

    pub fn get_request_route(&self, id: &str) -> Result<Option<RemoteRequestRoute>> {
        self.query_one(
            "SELECT json_object('requestId',request_id,'peerId',peer_id,'callerThreadId',caller_thread_id,'shareId',share_id,'deadlineMs',deadline_ms,'state',state) FROM remote_request_routes WHERE request_id=?1",
            &[&id],
        )
    }

    pub fn delete_request_route(&mut self, id: &str) -> Result<bool> {
        Ok(self.conn.execute(
            "DELETE FROM remote_request_routes WHERE request_id=?1",
            [id],
        )? > 0)
    }

    pub fn enqueue_reply(&mut self, e: &TeamReplyOutboxEntry) -> Result<()> {
        self.conn.execute(
            "INSERT OR REPLACE INTO team_reply_outbox(request_id,peer_id,payload_json,attempts,next_retry_ms,deadline_ms) VALUES(?1,?2,?3,?4,?5,?6)",
            params![&e.request_id, &e.peer_id, &e.payload_json, e.attempts, e.next_retry_ms, e.deadline_ms],
        )?;
        Ok(())
    }

    pub fn due_replies(&self, now: i64) -> Result<Vec<TeamReplyOutboxEntry>> {
        query_json(
            &self.conn,
            "SELECT json_object('requestId',request_id,'peerId',peer_id,'payloadJson',payload_json,'attempts',attempts,'nextRetryMs',next_retry_ms,'deadlineMs',deadline_ms) FROM team_reply_outbox WHERE next_retry_ms<=?1 ORDER BY next_retry_ms ASC,request_id ASC",
            &[&now],
        )
    }

    pub fn mark_reply_attempt(&mut self, id: &str, next_retry_ms: i64) -> Result<bool> {
        Ok(self.conn.execute(
            "UPDATE team_reply_outbox SET attempts=attempts+1,next_retry_ms=?2 WHERE request_id=?1",
            params![id, next_retry_ms],
        )? > 0)
    }

    pub fn ack_reply(&mut self, id: &str) -> Result<bool> {
        Ok(self
            .conn
            .execute("DELETE FROM team_reply_outbox WHERE request_id=?1", [id])?
            > 0)
    }

    pub fn record_share_read(&mut self, share_id: &str, at_ms: i64) -> Result<()> {
        self.conn.execute("INSERT INTO share_activity(share_id,last_read_at_ms) VALUES(?1,?2) ON CONFLICT(share_id) DO UPDATE SET last_read_at_ms=excluded.last_read_at_ms", params![share_id, at_ms])?;
        Ok(())
    }

    pub fn record_share_request(&mut self, share_id: &str, peer: &str, at_ms: i64) -> Result<()> {
        self.conn.execute("INSERT INTO share_activity(share_id,last_request_at_ms,last_request_peer) VALUES(?1,?2,?3) ON CONFLICT(share_id) DO UPDATE SET last_request_at_ms=excluded.last_request_at_ms,last_request_peer=excluded.last_request_peer", params![share_id, at_ms, peer])?;
        Ok(())
    }

    pub fn get_share_activity(&self, share_id: &str) -> Result<Option<ShareActivity>> {
        self.query_one(
            "SELECT json_object('shareId',share_id,'lastReadAtMs',last_read_at_ms,'lastRequestAtMs',last_request_at_ms,'lastRequestPeer',last_request_peer) FROM share_activity WHERE share_id=?1",
            &[&share_id],
        )
    }

    /// Erases all user/share identifiers (including revocation target IDs) for
    /// local history deletion while advancing the monotonic `share_set_version`
    /// so peers synchronizing with this host observe the newer empty share set.
    pub fn clear_history_preserving_identity(&mut self) -> Result<()> {
        self.durable(|db| {
            let tx = db.write_tx()?;
            let (next_ver, host_id) = (bump_version(&tx)?, read_meta(&tx, META_HOST_ID)?);
            tx.execute_batch("DELETE FROM team_share_acl; DELETE FROM team_shares; DELETE FROM team_share_revocations; DELETE FROM remote_routes; DELETE FROM remote_request_routes; DELETE FROM team_reply_outbox; DELETE FROM share_activity; DELETE FROM team_meta;")?;
            write_meta(&tx, META_SHARE_SET_VERSION, &next_ver.to_string())?;
            if let Some(host) = host_id {
                write_meta(&tx, META_HOST_ID, &host)?;
            }
            tx.commit()?;
            if let Err(err) = db.conn.execute_batch("VACUUM;") {
                warn!(error = %format!("{err:#}"), "could not VACUUM team-sharing.sqlite after history clear");
            }
            Ok(())
        })
    }

    pub(crate) fn purge_thread(&mut self, thread_id: &str) -> Result<()> {
        self.durable(|db| {
            let tx = db.write_tx()?;
            let q = "SELECT id FROM team_shares WHERE target_kind='thread' AND target_id=?1";
            if let Some(sid) = tx
                .query_row(q, [thread_id], |r| r.get::<_, String>(0))
                .optional()?
            {
                Self::revoke_row(&tx, &sid, "thread", thread_id)?;
            }
            let r1 = "DELETE FROM remote_request_routes WHERE caller_thread_id=?1";
            let r2 = "DELETE FROM remote_routes WHERE object_kind='thread' AND object_id=?1";
            tx.execute(r1, [thread_id])?;
            tx.execute(r2, [thread_id])?;
            tx.commit()?;
            Ok(())
        })
    }

    pub(crate) fn blocking_move_entries(&self) -> Result<Vec<String>> {
        let mut out = Vec::new();
        for (sql, label) in [
            ("SELECT count(*) FROM team_shares", "active team share(s)"),
            (
                "SELECT count(*) FROM team_reply_outbox",
                "unsent team-sharing reply(ies)",
            ),
        ] {
            let n: i64 = self.conn.query_row(sql, [], |r| r.get(0))?;
            if n > 0 {
                out.push(format!("{n} {label}"));
            }
        }
        Ok(out)
    }

    pub(crate) fn clear_move_entries(&mut self) -> Result<Vec<String>> {
        self.durable(|db| {
            let tx = db.write_tx()?;
            let mut cleared = Vec::new();
            let n: i64 = tx.query_row("SELECT count(*) FROM team_shares", [], |r| r.get(0))?;
            if n > 0 {
                let (v, at) = (bump_version(&tx)?, now_ms());
                let sql = "INSERT OR REPLACE INTO team_share_revocations(target_kind,target_id,revoked_version,revoked_at_ms) SELECT target_kind,target_id,?1,?2 FROM team_shares";
                tx.execute(sql, params![v, at])?;
                tx.execute("DELETE FROM team_shares", [])?;
                cleared.push(format!("{n} active team share(s)"));
            }
            for (sql, label) in [
                ("DELETE FROM team_reply_outbox", "unsent team-sharing reply(ies)"),
                ("DELETE FROM remote_request_routes", "pending team request route(s)"),
            ] {
                let n = tx.execute(sql, [])?;
                if n > 0 {
                    cleared.push(format!("{n} {label}"));
                }
            }
            tx.execute("DELETE FROM share_activity", [])?;
            tx.commit()?;
            Ok(cleared)
        })
    }
}
