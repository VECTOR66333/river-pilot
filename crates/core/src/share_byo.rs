//! Bring-your-own (BYO) HTTP [`ShareProvider`] backend, forward/rollback-safe
//! `share-providers.toml` storage, and single-slot destination-tagged secrets.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result, anyhow, bail, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use reqwest::header::{HeaderName, HeaderValue};
use reqwest::{Method, RequestBuilder, Response, StatusCode, Url};
use river_pilot_harness::tools::BoxFuture;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeroize::Zeroizing;

use crate::api_keys::Secrets;
use crate::app::Core;
use crate::artifact_shares::{
    self as shares, ShareAudienceKind as Audience, ShareProvider, ShareRemoteResult, ShareRevoke,
    ShareUpload,
};
use crate::http_body::{ReadCappedError, read_capped};
use crate::store::Store;

/// Filename stored beside the profile's `config.toml`.
pub const FILE: &str = "share-providers.toml";
/// Hard upper bound on HTTP response bodies read from a BYO share endpoint.
pub const MAX_RESPONSE_BYTES: usize = 256 * 1024;
/// Keeps `share-{8hex}-{id}` inside the 64-char secret-account budget (`64 - 15 = 49`).
pub const MAX_PROVIDER_ID_LEN: usize = 49;
/// Bounded timeout for lightweight `HEAD <base>/shares` connection probes.
const HTTP_REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
#[cfg(test)]
pub(crate) const PROBE_TIMEOUT_CAP: Duration = HTTP_REQUEST_TIMEOUT;
/// Serializes in-process writes; cross-process writes are atomic last-writer-wins.
static SAVE_LOCK: parking_lot::Mutex<()> = parking_lot::Mutex::new(());
fn default_auth_header() -> String {
    "Authorization".into()
}
fn default_auth_scheme() -> String {
    "Bearer".into()
}
pub(crate) fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| !s.is_empty())
}
fn scrub_reqwest(err: reqwest::Error) -> String {
    if err.is_timeout() {
        return "request timed out".into();
    }
    crate::credentials::scrub(&err.without_url().to_string())
}
fn redact_err(err: &anyhow::Error, needles: &[&str]) -> String {
    let mut msg = crate::credentials::scrub(&format!("{err:#}"));
    for s in needles.iter().copied().filter(|s| !s.is_empty()) {
        msg = msg.replace(s, "[REDACTED]");
    }
    msg
}
/// Rejects provider IDs reserved by built-in share providers (e.g. `github-gist`).
pub(crate) fn ensure_not_reserved(id: &str) -> Result<()> {
    let builtin = crate::modules::share_providers();
    let taken = id == crate::share_github::GIST_PROVIDER_ID || builtin.iter().any(|p| p.id() == id);
    ensure!(!taken, "Provider id {id:?} is reserved");
    Ok(())
}
/// Configuration for one BYO HTTP share provider (`kind = "http"`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct HttpProviderConfig {
    pub id: String,
    pub label: String,
    pub url: String,
    #[serde(default = "default_auth_header")]
    pub auth_header: String,
    #[serde(default = "default_auth_scheme")]
    pub auth_scheme: String,
    #[serde(default)]
    pub auth_gated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audience_label: Option<String>,
    /// Unrecognized future fields preserved verbatim across load/save cycles.
    #[serde(default, flatten)]
    pub extra: toml::Table,
}
impl HttpProviderConfig {
    /// User-facing audience label, falling back to a default derived from `auth_gated`.
    pub fn effective_audience_label(&self) -> &str {
        let def = if self.auth_gated {
            "Restricted"
        } else {
            "Anyone with the link"
        };
        non_empty(self.audience_label.as_deref()).unwrap_or(def)
    }
    /// Validates and canonicalizes fields while allowing existing built-in ID clashes to load.
    pub fn validate_and_normalize(&mut self) -> Result<()> {
        self.id = normalize_id(&self.id)?;
        self.label = clean_text(&self.label, 80)?;
        ensure!(!self.label.is_empty(), "Display label is required");
        self.url = canonical_dest(self)?;
        let header = non_empty(Some(&self.auth_header)).unwrap_or("Authorization");
        let parsed = HeaderName::from_bytes(header.as_bytes()).context("Invalid auth header")?;
        const BANNED: &str = "host content-length transfer-encoding connection cookie upgrade \
            te trailer proxy-authorization content-type expect keep-alive proxy-connection \
            accept-encoding";
        let banned = BANNED.split_whitespace().any(|h| h == parsed.as_str());
        ensure!(!banned, "Forbidden auth header");
        self.auth_header = header.into();
        self.auth_scheme = validate_auth_scheme(&self.auth_scheme)?;
        if let Some(raw) = self.audience_label.as_deref() {
            let trimmed = clean_text(raw, 120)?;
            self.audience_label = (!trimmed.is_empty()).then_some(trimmed);
        }
        self.extra.remove("kind");
        Ok(())
    }
}
/// Mutation blocked by outstanding or forgotten shares for a BYO provider.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ShareProviderAction {
    ChangeUrl,
    ReAdd,
    Delete,
}
/// Reason a BYO share provider ID cannot be repointed, re-added, or deleted.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OutstandingSharesError {
    /// Active, pending, in-flight, or uncertain shares must be revoked first.
    ActiveOrPending {
        provider_id: String,
        action: ShareProviderAction,
    },
    /// Forgotten (`abandoned`) shares remain recorded for this ID; pick a new ID.
    RetiredByForgottenShares {
        provider_id: String,
        action: ShareProviderAction,
    },
}
impl std::fmt::Display for OutstandingSharesError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use ShareProviderAction::*;
        let (id, a, retired) = match self {
            Self::ActiveOrPending {
                provider_id,
                action,
            } => (provider_id, *action, false),
            Self::RetiredByForgottenShares {
                provider_id,
                action,
            } => (provider_id, *action, true),
        };
        let p = match a {
            ChangeUrl => "changing its URL",
            ReAdd => "re-adding it",
            Delete => "deleting it",
        };
        match (retired, a) {
            (false, _) => write!(
                f,
                "Revoke active or pending shares for provider {id:?} before {p}"
            ),
            (true, Delete) => write!(
                f,
                "Provider {id:?} is retired because forgotten shares remain recorded; it cannot be deleted"
            ),
            (true, _) => write!(
                f,
                "Provider {id:?} is retired by forgotten shares; choose a new ID instead of {p}"
            ),
        }
    }
}
impl std::error::Error for OutstandingSharesError {}
/// Entry in `share-providers.toml`; unrecognized kinds and invalid `"http"` stay in `Unknown`.
#[derive(Clone, Debug, PartialEq)]
pub enum ProviderEntry {
    Http(HttpProviderConfig),
    Unknown(toml::Value),
}
impl ProviderEntry {
    pub fn id(&self) -> Option<String> {
        match self {
            Self::Http(cfg) => Some(cfg.id.clone()),
            Self::Unknown(val) => non_empty(val.get("id")?.as_str()).map(str::to_ascii_lowercase),
        }
    }
}
#[derive(Deserialize)]
struct RawFile {
    #[serde(default)]
    providers: Vec<toml::Value>,
    #[serde(default, flatten)]
    extra: toml::Table,
}
fn de_zeroizing<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Zeroizing<String>, D::Error> {
    String::deserialize(d).map(Zeroizing::new)
}
#[derive(Deserialize)]
struct SecretEnvelope {
    dest: String,
    #[serde(deserialize_with = "de_zeroizing")]
    secret: Zeroizing<String>,
}
#[derive(Serialize)]
struct SecretEnvelopeRef<'a> {
    dest: &'a str,
    secret: &'a str,
}
/// Parsed contents of `share-providers.toml` (with unknown top-level keys in `extra`).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ShareProvidersFile {
    pub entries: Vec<ProviderEntry>,
    pub extra: toml::Table,
}
fn parse_http_table(table: &toml::Table) -> Result<HttpProviderConfig> {
    let mut body = table.clone();
    body.remove("kind");
    let mut cfg: HttpProviderConfig = toml::Value::Table(body).try_into()?;
    cfg.validate_and_normalize()?;
    Ok(cfg)
}
impl ShareProvidersFile {
    /// Path to `share-providers.toml` beside the profile's `config.toml`.
    pub fn path_beside(config_path: &Path) -> PathBuf {
        config_path.with_file_name(FILE)
    }
    /// Parses `share-providers.toml`, preserving unknown kinds, invalid `"http"`, and top-level keys.
    pub fn parse_str(text: &str) -> Result<Self> {
        let raw: RawFile = toml::from_str(text).context("Parsing share-providers.toml")?;
        let mut entries = Vec::with_capacity(raw.providers.len());
        let mut seen = HashSet::new();
        for item in raw.providers {
            let table = item.as_table().context("Provider entry must be a table")?;
            let kind = table.get("kind").and_then(toml::Value::as_str);
            let kind = non_empty(kind).context("Missing kind")?;
            let entry = if kind == "http" {
                match parse_http_table(table) {
                    Ok(cfg) => ProviderEntry::Http(cfg),
                    Err(err) => {
                        tracing::warn!(error = %format!("{err:#}"), "preserving invalid http share provider entry");
                        ProviderEntry::Unknown(item)
                    }
                }
            } else {
                ProviderEntry::Unknown(item)
            };
            if let Some(id) = entry.id() {
                ensure!(seen.insert(id.clone()), "Duplicate provider id {id:?}");
            }
            entries.push(entry);
        }
        let extra = raw.extra;
        Ok(Self { entries, extra })
    }
    /// Loads `share-providers.toml` via the no-follow private-file reader (empty if absent).
    pub fn load_from(path: &Path) -> Result<Self> {
        let bytes = crate::private_file::read(path, "share providers config")
            .with_context(|| format!("Reading {}", path.display()))?;
        match bytes {
            Some(bytes) => {
                let text = String::from_utf8(bytes)
                    .with_context(|| format!("Reading {}", path.display()))?;
                Self::parse_str(&text)
            }
            None => Ok(Self::default()),
        }
    }
    /// Writes `share-providers.toml` privately, preserving unknown entries and top-level keys.
    pub fn save_to(&self, path: &Path) -> Result<()> {
        let mut seen = HashSet::new();
        let mut providers = Vec::with_capacity(self.entries.len());
        for entry in &self.entries {
            let (id, val) = match entry {
                ProviderEntry::Http(cfg) => {
                    let mut normalized = cfg.clone();
                    normalized.validate_and_normalize()?;
                    let mut value = toml::Value::try_from(&normalized)?;
                    let table = value.as_table_mut().context("Expected table")?;
                    table.insert("kind".into(), "http".into());
                    (Some(normalized.id), value)
                }
                ProviderEntry::Unknown(val) => {
                    let kind = val.get("kind").and_then(toml::Value::as_str);
                    ensure!(val.is_table() && non_empty(kind).is_some(), "Invalid entry");
                    (entry.id(), val.clone())
                }
            };
            if let Some(id) = id {
                ensure!(seen.insert(id.clone()), "Duplicate provider id {id:?}");
            }
            providers.push(val);
        }
        let mut root = self.extra.clone();
        root.remove("providers");
        if !providers.is_empty() {
            root.insert("providers".into(), providers.into());
        }
        let text = toml::to_string_pretty(&root)?;
        crate::private_file::write(path, text.as_bytes(), "share providers config")
    }
    fn find_http(&self, id: &str) -> Option<&HttpProviderConfig> {
        self.entries.iter().find_map(|e| match e {
            ProviderEntry::Http(c) if c.id == id => Some(c),
            _ => None,
        })
    }
    fn http_pos(&self, id: &str) -> Result<Option<usize>> {
        let entries = &self.entries;
        let pos = entries.iter().position(|e| e.id().as_deref() == Some(id));
        let ok = pos.is_none_or(|idx| matches!(entries[idx], ProviderEntry::Http(_)));
        ensure!(
            ok,
            "Provider id {id:?} is reserved by an unrecognized entry"
        );
        Ok(pos)
    }

    fn build_providers_status(&self, p: &Path, s: Arc<dyn Secrets>) -> Result<ByoLoad> {
        let mut out = ByoLoad::default();
        for entry in &self.entries {
            match entry {
                ProviderEntry::Unknown(val) => {
                    if let Some(id) = entry.id() {
                        out.unavailable_ids.insert(id);
                    }
                    let k = val.get("kind").and_then(toml::Value::as_str).map(str::trim);
                    if k.is_none_or(|s| s.eq_ignore_ascii_case("http")) {
                        out.failed = true;
                    }
                }
                ProviderEntry::Http(cfg) if ensure_not_reserved(&cfg.id).is_err() => {
                    tracing::warn!(id = %cfg.id, "skipping BYO provider colliding with built-in");
                }
                ProviderEntry::Http(cfg) => {
                    match HttpByoShareProvider::new(cfg.clone(), p.to_path_buf(), s.clone()) {
                        Ok(built) => out.providers.push(Arc::new(built)),
                        Err(err) => {
                            out.failed = true;
                            out.unavailable_ids.insert(cfg.id.clone());
                            tracing::warn!(provider = %cfg.id, error = %format!("{err:#}"), "skipping invalid BYO HTTP provider");
                        }
                    }
                }
            }
        }
        Ok(out)
    }
    /// Builds active [`ShareProvider`] instances, skipping unknown kinds and invalid entries.
    pub fn build_providers(&self, p: &Path, s: Arc<dyn Secrets>) -> Result<Providers> {
        Ok(self.build_providers_status(p, s)?.providers)
    }
}
/// Disjoint profile-scoped secret slot (`share-{hash}-{id}`) for BYO provider `id`.
pub fn secret_account(config_path: &Path, id: &str) -> String {
    crate::api_keys::share_account_for(config_path, id)
}
/// Canonical destination URL used both as endpoint base and secret-envelope binding.
pub fn canonical_dest(config: &HttpProviderConfig) -> Result<String> {
    let url = validate_url(&config.url, false)?;
    Ok(url.as_str().trim_end_matches('/').into())
}
/// Reads the provider's secret; returns `Ok(None)` when absent or bound to another destination.
pub fn read_secret(
    secrets: &dyn Secrets,
    config_path: &Path,
    config: &HttpProviderConfig,
) -> Result<Option<Zeroizing<String>>> {
    let expected = canonical_dest(config)?;
    let acct = secret_account(config_path, &normalize_id(&config.id)?);
    let Some(raw) = secrets
        .read_optional(&acct)
        .map_err(|_| anyhow!("Failed to read share secret"))?
    else {
        return Ok(None);
    };
    let raw = Zeroizing::new(raw);
    let mut env: SecretEnvelope =
        serde_json::from_str(&raw).map_err(|_| anyhow!("Invalid share secret"))?;
    let trimmed = env.secret.trim();
    if env.dest != expected || trimmed.is_empty() {
        return Ok(None);
    }
    if trimmed.len() != env.secret.len() {
        env.secret = Zeroizing::new(trimmed.to_owned());
    }
    Ok(Some(env.secret))
}
/// Classifies any shares blocking `action` on `provider_id`.
pub fn outstanding_shares_error(
    store: &Store,
    provider_id: &str,
    action: ShareProviderAction,
) -> Result<Option<OutstandingSharesError>> {
    const SQL: &str = "SELECT \
        EXISTS(SELECT 1 FROM artifact_shares WHERE provider = ?1 \
          AND (state NOT IN ('revoked', 'abandoned') OR upload_uncertain = 1 OR upload_in_flight = 1)), \
        EXISTS(SELECT 1 FROM artifact_shares WHERE provider = ?1 AND state = 'abandoned')";
    let (active, abandoned): (bool, bool) = store
        .conn
        .query_row(SQL, [provider_id], |r| Ok((r.get(0)?, r.get(1)?)))?;
    let provider_id = provider_id.to_owned();
    Ok(if active {
        Some(OutstandingSharesError::ActiveOrPending {
            provider_id,
            action,
        })
    } else if abandoned {
        Some(OutstandingSharesError::RetiredByForgottenShares {
            provider_id,
            action,
        })
    } else {
        None
    })
}
/// Whether `provider_id` has non-revoked, abandoned, in-flight, or uncertain shares.
pub fn has_outstanding_shares(store: &Store, provider_id: &str) -> Result<bool> {
    Ok(outstanding_shares_error(store, provider_id, ShareProviderAction::Delete)?.is_some())
}
fn ensure_no_outstanding_shares(
    store: &Store,
    id: &str,
    action: ShareProviderAction,
) -> Result<()> {
    if let Some(err) = outstanding_shares_error(store, id, action)? {
        return Err(err.into());
    }
    Ok(())
}
type WithStore<'a> = &'a dyn Fn(&mut dyn FnMut(&Store) -> Result<()>) -> Result<()>;

fn save_provider_inner(
    config_path: &Path,
    secrets: &dyn Secrets,
    with_store: WithStore<'_>,
    mut config: HttpProviderConfig,
    secret: Option<&str>,
    create_only: bool,
    mut coord: Option<(&ByoState, &mut Option<String>)>,
) -> Result<HttpProviderConfig> {
    config.validate_and_normalize()?;
    let id = config.id.clone();
    ensure_not_reserved(&id)?;
    let _lock = SAVE_LOCK.lock();
    let path = ShareProvidersFile::path_beside(config_path);
    let acct = secret_account(config_path, &id);
    let mut file = ShareProvidersFile::load_from(&path)?;
    let pos = file.http_pos(&id)?;
    ensure!(
        !(create_only && pos.is_some()),
        "Share provider {id:?} already exists; choose a new ID or edit the existing destination"
    );
    let mut url_changed = false;
    let guard_action = if let Some(idx) = pos {
        if let ProviderEntry::Http(existing) = &file.entries[idx] {
            url_changed = canonical_dest(existing)? != config.url;
            for (k, v) in &existing.extra {
                config.extra.entry(k.clone()).or_insert_with(|| v.clone());
            }
        }
        file.entries[idx] = ProviderEntry::Http(config.clone());
        url_changed.then_some(ShareProviderAction::ChangeUrl)
    } else {
        file.entries.push(ProviderEntry::Http(config.clone()));
        Some(ShareProviderAction::ReAdd)
    };
    let _mut_guard = coord.as_ref().map(|(c, _)| c.begin_mutation(&id));
    if let Some(action) = guard_action {
        with_store(&mut |s| ensure_no_outstanding_shares(s, &id, action))?;
    }
    let trimmed = secret.map(str::trim);
    let encoded = if let Some(token) = trimmed.filter(|t| !t.is_empty()) {
        build_auth_value(&config.auth_scheme, token)?;
        let raw = serde_json::to_string(&SecretEnvelopeRef {
            dest: &config.url,
            secret: token,
        })
        .map_err(|_| anyhow!("Encode share secret"))?;
        Some((token, Zeroizing::new(raw)))
    } else {
        None
    };
    with_store(&mut |s| {
        if let Some(action) = guard_action {
            ensure_no_outstanding_shares(s, &id, action)?;
        }
        if let Some((c, _)) = coord.as_ref() {
            c.fence_write(&id);
        }
        file.save_to(&path)?;
        if let Some((c, written)) = coord.as_mut() {
            c.fence_write(&id);
            **written = Some(id.clone());
        }
        Ok(())
    })?;
    if let Some((token, raw)) = encoded {
        secrets
            .save(&acct, &raw)
            .map_err(|e| anyhow!("Save share secret: {}", redact_err(&e, &[&raw, token])))?;
    } else if trimmed == Some("") || url_changed {
        secrets
            .delete(&acct)
            .map_err(|e| anyhow!("Remove share secret: {}", redact_err(&e, &[])))?;
    }
    Ok(config)
}
/// Saves/updates an HTTP provider with short-locked store checks and lock-free secret I/O.
pub fn save_provider(
    config_path: &Path,
    secrets: &dyn Secrets,
    with_store: impl Fn(&mut dyn FnMut(&Store) -> Result<()>) -> Result<()>,
    config: HttpProviderConfig,
    secret: Option<&str>,
) -> Result<HttpProviderConfig> {
    save_provider_inner(
        config_path,
        secrets,
        &with_store,
        config,
        secret,
        false,
        None,
    )
}
fn delete_provider_inner(
    config_path: &Path,
    secrets: &dyn Secrets,
    with_store: WithStore<'_>,
    id: &str,
    coord: Option<&ByoState>,
) -> Result<bool> {
    let norm = normalize_id(id)?;
    let _lock = SAVE_LOCK.lock();
    let path = ShareProvidersFile::path_beside(config_path);
    let acct = secret_account(config_path, &norm);
    let mut file = ShareProvidersFile::load_from(&path)?;
    let Some(pos) = file.http_pos(&norm)? else {
        return Ok(false);
    };
    let _mut_guard = coord.map(|c| c.begin_mutation(&norm));
    with_store(&mut |s| ensure_no_outstanding_shares(s, &norm, ShareProviderAction::Delete))?;
    let prev_secret = secrets
        .read_optional(&acct)
        .map_err(|_| anyhow!("Failed to read share secret"))?
        .map(Zeroizing::new);
    secrets
        .delete(&acct)
        .map_err(|e| anyhow!("Remove share secret: {}", redact_err(&e, &[])))?;
    file.entries.remove(pos);
    let write_res = with_store(&mut |s| {
        ensure_no_outstanding_shares(s, &norm, ShareProviderAction::Delete)?;
        if let Some(c) = coord {
            c.fence_write(&norm);
        }
        file.save_to(&path)?;
        if let Some(c) = coord {
            c.fence_write(&norm);
        }
        Ok(())
    });
    if let Err(err) = write_res {
        if let Some(prev) = prev_secret
            && let Err(e) = secrets.save(&acct, &prev)
        {
            let inner = serde_json::from_str::<SecretEnvelope>(&prev)
                .ok()
                .map(|s| s.secret);
            let needles = [prev.as_str(), inner.as_deref().map_or("", String::as_str)];
            tracing::warn!(provider = %norm, error = %redact_err(&e, &needles), "secret restore failed");
        }
        return Err(err);
    }
    Ok(true)
}
/// Blocks deletion with outstanding shares, removes secret outside store lock, and restores it on abort.
pub fn delete_provider(
    config_path: &Path,
    secrets: &dyn Secrets,
    with_store: impl Fn(&mut dyn FnMut(&Store) -> Result<()>) -> Result<()>,
    id: &str,
) -> Result<bool> {
    delete_provider_inner(config_path, secrets, &with_store, id, None)
}
pub(crate) fn reset_secret_accounts(config_path: &Path, secrets: &dyn Secrets) {
    let path = ShareProvidersFile::path_beside(config_path);
    let Some(text) = crate::api_keys::read_config_for_reset(&path) else {
        return;
    };
    let Ok(raw) = toml::from_str::<RawFile>(&text) else {
        tracing::warn!(path = %path.display(), "reading {FILE} for reset failed");
        return;
    };
    for entry in &raw.providers {
        if let Some(Ok(id)) = entry
            .get("id")
            .and_then(toml::Value::as_str)
            .map(normalize_id)
        {
            let acct = secret_account(config_path, &id);
            if let Err(err) = secrets.delete(&acct) {
                tracing::warn!(%acct, error = %format!("{err:#}"), "reset secret delete failed");
            }
        }
    }
}
fn normalize_id(raw: &str) -> Result<String> {
    let id = raw.trim().to_ascii_lowercase();
    let valid_byte = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
    let good = !id.is_empty() && id.len() <= MAX_PROVIDER_ID_LEN && id.bytes().all(valid_byte);
    let dashes = !id.starts_with('-') && !id.ends_with('-') && !id.contains("--");
    ensure!(good && dashes, "Invalid share provider id");
    Ok(id)
}
fn clean_text(raw: &str, max_chars: usize) -> Result<String> {
    let trimmed = raw.trim();
    let ok = trimmed.chars().count() <= max_chars && !trimmed.chars().any(char::is_control);
    ensure!(ok, "Invalid field value");
    Ok(trimmed.into())
}
/// Validates an HTTP auth scheme as empty (raw token) or an RFC 7230 token (`tchar`).
fn validate_auth_scheme(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    let is_tchar = |b: u8| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b);
    let ok = trimmed.len() <= 64 && trimmed.bytes().all(is_tchar);
    ensure!(ok, "Invalid auth scheme");
    Ok(trimmed.into())
}
/// Builds a sensitive auth [`HeaderValue`] without emitting token material in errors.
pub(crate) fn build_auth_value(scheme: &str, token: &str) -> Result<HeaderValue> {
    let mut raw = Zeroizing::new(String::with_capacity(scheme.len() + 1 + token.len()));
    if !scheme.is_empty() {
        raw.push_str(scheme);
        raw.push(' ');
    }
    raw.push_str(token);
    let mut val = HeaderValue::from_str(&raw).map_err(|_| anyhow!("Invalid auth token"))?;
    val.set_sensitive(true);
    Ok(val)
}
/// Security rule: HTTPS-only except loopback (`provider::is_loopback_url`),
/// no URL credentials, and no query/fragment on configured base URLs.
pub(crate) fn validate_url(raw: &str, allow_query: bool) -> Result<Url> {
    let trimmed = raw.trim();
    let bad = trimmed.is_empty() || trimmed.chars().any(|c| c.is_control() || c.is_whitespace());
    ensure!(!bad, "Invalid URL");
    let url = Url::parse(trimmed).context("Invalid URL")?;
    let has_creds = !url.username().is_empty() || url.password().is_some();
    ensure!(!has_creds, "URL credentials are not allowed");
    let has_query = url.query().is_some() || url.fragment().is_some();
    ensure!(allow_query || !has_query, "No query/fragment");
    ensure!(url.host_str().is_some(), "Missing URL host");
    let is_loopback = crate::provider::is_loopback_url(url.as_str());
    let allowed = url.scheme() == "https" || (url.scheme() == "http" && is_loopback);
    ensure!(allowed, "Share URL must use HTTPS (or loopback HTTP)");
    Ok(url)
}

fn valid_remote_id(id: &str) -> bool {
    let ok = !id.is_empty() && id.len() <= 256 && !matches!(id, "." | "..");
    ok && !id.chars().any(char::is_control)
}

fn revoked_json_flag(raw: &[u8]) -> Option<bool> {
    serde_json::from_slice::<Value>(raw)
        .ok()
        .and_then(|val| val.as_object()?.get("revoked")?.as_bool())
}

async fn read_response_body(resp: Response) -> Result<Vec<u8>> {
    read_capped(resp, MAX_RESPONSE_BYTES)
        .await
        .map_err(|err| match err {
            ReadCappedError::TooLarge => {
                anyhow!("Response exceeded size limit ({MAX_RESPONSE_BYTES} bytes)")
            }
            ReadCappedError::Timeout => anyhow!("Reading response timed out"),
            ReadCappedError::Transport(err) => {
                anyhow!("Reading response: {}", scrub_reqwest(err))
            }
        })
}

/// HTTP-backed BYO [`ShareProvider`] with redirect refusal, bounded reads, and
/// destination-bound credentials.
pub struct HttpByoShareProvider {
    config: HttpProviderConfig,
    config_path: PathBuf,
    secrets: Arc<dyn Secrets>,
    client: reqwest::Client,
    timeout: Duration,
}

impl HttpByoShareProvider {
    pub fn new(
        mut config: HttpProviderConfig,
        config_path: PathBuf,
        secrets: Arc<dyn Secrets>,
    ) -> Result<Self> {
        config.validate_and_normalize()?;
        ensure_not_reserved(&config.id)?;
        // Security rule: never follow redirects so auth headers cannot leak cross-origin.
        let client = rustls_provider::http_client()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .connect_timeout(Duration::from_secs(10))
            .build()?;
        Ok(Self {
            config,
            config_path,
            secrets,
            client,
            timeout: Duration::from_secs(60),
        })
    }

    #[cfg(test)]
    pub(crate) fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    fn endpoint_url(&self, segments: &[&str]) -> Result<Url> {
        let mut url = self.config.url.trim_end_matches('/').to_owned();
        for seg in segments {
            url.push('/');
            url.push_str(&urlencoding::encode(seg));
        }
        Url::parse(&url).context("Invalid endpoint URL")
    }

    async fn resolve_token(&self, secret: Option<&str>) -> Result<Option<Zeroizing<String>>> {
        if let Some(tok) = non_empty(secret) {
            return Ok(Some(Zeroizing::new(tok.to_owned())));
        }
        let (s, p, c) = (
            self.secrets.clone(),
            self.config_path.clone(),
            self.config.clone(),
        );
        tokio::task::spawn_blocking(move || read_secret(s.as_ref(), &p, &c)).await?
    }

    fn build_req(&self, m: Method, url: Url, tok: Option<&str>) -> Result<RequestBuilder> {
        let mut req = self.client.request(m, url).timeout(self.timeout);
        if let Some(tok) = tok {
            let name = HeaderName::from_bytes(self.config.auth_header.as_bytes())?;
            req = req.header(name, build_auth_value(&self.config.auth_scheme, tok)?);
        }
        Ok(req)
    }

    pub(crate) async fn prepare(
        &self,
        method: Method,
        url: Url,
        secret_override: Option<&str>,
    ) -> Result<RequestBuilder> {
        let tok = self.resolve_token(secret_override).await?;
        self.build_req(method, url, tok.as_deref().map(String::as_str))
    }

    async fn send(&self, req: RequestBuilder, op: &str) -> Result<Response> {
        let map_err = |err| anyhow!("{op}: {}", scrub_reqwest(err));
        let resp = req.send().await.map_err(map_err)?;
        let code = resp.status().as_u16();
        ensure!(
            !resp.status().is_redirection(),
            "Share endpoint redirected (HTTP {code}); redirects are refused"
        );
        Ok(resp)
    }

    fn validate_upload(
        &self,
        upload: &ShareUpload,
        is_update: bool,
    ) -> Result<(Url, Option<String>)> {
        ensure!(
            self.supports_audience(upload.audience_kind),
            "Unsupported share audience"
        );
        let is_text = std::str::from_utf8(&upload.bytes).is_ok()
            && !upload.bytes.contains(&0)
            && !shares::is_unsupported_binary_or_image(&upload.bytes, None);
        ensure!(is_text, "{}", shares::UNSUPPORTED_BINARY_SHARE_ERROR);
        if is_update {
            let remote_id = non_empty(upload.remote_id.as_deref()).context("Remote id required")?;
            ensure!(valid_remote_id(remote_id), "Invalid remote share id");
            let url = self.endpoint_url(&["shares", remote_id])?;
            return Ok((url, Some(remote_id.to_owned())));
        }
        Ok((self.endpoint_url(&["shares"])?, None))
    }

    async fn send_upload(
        &self,
        core: &Core,
        upload: ShareUpload,
        is_update: bool,
    ) -> Result<ShareRemoteResult> {
        if is_update
            && let Some(remaining) = core
                .state
                .shares
                .uncertain_upload_grace_remaining(&upload.share_id)
        {
            return Err(shares::UploadGraceActiveError { remaining }.into());
        }
        let (url, expected_id) = self
            .validate_upload(&upload, is_update)
            .map_err(shares::PreUploadError)?;
        let method = if is_update { Method::PUT } else { Method::POST };
        let req = self
            .prepare(method, url, None)
            .await
            .map_err(shares::PreUploadError)?;
        let payload = json!({
            "shareId": upload.share_id,
            "sourceKey": upload.source_key,
            "startedAtMs": upload.upload_started_at_ms,
            "title": upload.title,
            "filename": upload.filename,
            "contentType": upload.content_type,
            "revision": upload.revision,
            "liveSync": upload.live_sync,
            "bytesBase64": B64.encode(&upload.bytes),
        });
        let resp = self.send(req.json(&payload), "HTTP share upload").await?;
        let status = resp.status();
        let code = status.as_u16();
        if !matches!(status, StatusCode::OK | StatusCode::CREATED) {
            if is_update && matches!(status, StatusCode::NOT_FOUND | StatusCode::GONE) {
                let raw = read_response_body(resp).await?;
                let revoked_flag = revoked_json_flag(&raw);
                let gone = (status == StatusCode::GONE && revoked_flag != Some(false))
                    || (status == StatusCode::NOT_FOUND && revoked_flag == Some(true));
                if gone {
                    return Err(shares::ShareError::RemoteGone.into());
                }
            }
            bail!("Endpoint returned HTTP {code}");
        }
        let raw = read_response_body(resp).await?;
        let body: Value = serde_json::from_slice(&raw).context("Parsing endpoint JSON")?;
        let remote_id = if let Some(expected) = expected_id {
            if let Some(val) = body.get("id").filter(|v| !v.is_null()) {
                let raw_id = val
                    .as_str()
                    .context("Endpoint returned invalid remote share id during update")?;
                ensure!(
                    raw_id.trim() == expected,
                    "Endpoint changed remote share id during update"
                );
            }
            expected
        } else {
            let id = non_empty(body["id"].as_str()).context("Response missing id")?;
            ensure!(valid_remote_id(id), "Invalid remote share id");
            id.to_owned()
        };
        let raw_url = body["url"].as_str().or_else(|| body["shareUrl"].as_str());
        let url = validate_url(raw_url.context("Response missing url")?, true)?.into();
        Ok(ShareRemoteResult {
            remote_id,
            url,
            revision: Some(upload.revision),
            audience_label: Some(self.config.effective_audience_label().into()),
        })
    }

    /// Sends `HEAD <base>/shares` with an already-resolved optional secret and returns its status.
    /// Accepts `2xx` or `405 Method Not Allowed` (for minimal write-only BYO servers that omit `HEAD`).
    pub(crate) async fn probe_with_secret(&self, token: Option<Zeroizing<String>>) -> Result<u16> {
        let tok = token.as_deref().map(String::as_str);
        let req = self
            .build_req(Method::HEAD, self.endpoint_url(&["shares"])?, tok)?
            .timeout(self.timeout.min(HTTP_REQUEST_TIMEOUT));
        let resp = self
            .send(req, "Probe")
            .await
            .map_err(|e| anyhow!("{}", redact_err(&e, &[tok.unwrap_or("")])))?;
        match resp.status().as_u16() {
            s @ (200..=299 | 405) => Ok(s),
            s @ (401 | 403) => bail!("Endpoint rejected credentials (HTTP {s})"),
            s => bail!("Share endpoint returned HTTP {s}"),
        }
    }

    /// Lightweight `HEAD <base>/shares` probe to verify endpoint reachability and auth.
    pub async fn test_connection(&self, secret: Option<&str>) -> Result<String> {
        self.probe_with_secret(self.resolve_token(secret).await?)
            .await?;
        Ok(format!("Connected to {}", self.config.label))
    }
}

impl ShareProvider for HttpByoShareProvider {
    fn id(&self) -> &str {
        &self.config.id
    }
    fn label(&self) -> &str {
        &self.config.label
    }
    fn default_audience_kind(&self) -> Audience {
        if self.config.auth_gated {
            Audience::Custom
        } else {
            Audience::AnyoneWithLink
        }
    }
    fn supports_audience(&self, kind: Audience) -> bool {
        kind == self.default_audience_kind()
    }
    fn audience_label(&self, _kind: Audience, _emails: &[String]) -> String {
        self.config.effective_audience_label().into()
    }
    fn capabilities(&self) -> shares::ShareCapabilities {
        shares::ShareCapabilities {
            browser_url: true,
            auth_gated: self.config.auth_gated,
            live_updates: true,
            offline_durable: true,
            supports_email_acl: false,
        }
    }
    fn status<'a>(&'a self, _core: &'a Core) -> BoxFuture<'a, shares::ShareProviderStatus> {
        Box::pin(async { shares::ShareProviderStatus::Ready })
    }
    fn publish<'a>(
        &'a self,
        core: &'a Core,
        upload: ShareUpload,
    ) -> BoxFuture<'a, Result<ShareRemoteResult>> {
        Box::pin(async move { self.send_upload(core, upload, false).await })
    }
    fn update<'a>(
        &'a self,
        core: &'a Core,
        upload: ShareUpload,
    ) -> BoxFuture<'a, Result<ShareRemoteResult>> {
        Box::pin(async move { self.send_upload(core, upload, true).await })
    }
    fn revoke<'a>(&'a self, _core: &'a Core, req: ShareRevoke) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let remote_id = non_empty(req.remote_id.as_deref());
            let url = match remote_id {
                Some(id) if valid_remote_id(id) => self.endpoint_url(&["shares", id])?,
                Some(_) => bail!("Invalid remote share id"),
                None => self.endpoint_url(&["shares", "revoke-by-source"])?,
            };
            let method = remote_id.map_or(Method::POST, |_| Method::DELETE);
            let mut builder = self.prepare(method, url, None).await?;
            if remote_id.is_none() {
                builder = builder.json(&json!({
                    "shareId": req.share_id,
                    "sourceKey": req.source_key,
                    "revokedAtMs": req.revoked_at_ms,
                }));
            }
            let resp = self.send(builder, "HTTP share revoke").await?;
            let code = resp.status().as_u16();
            let raw = read_response_body(resp).await?;
            let json_revoked = revoked_json_flag(&raw);
            let confirmed = match (remote_id.is_some(), code) {
                (_, 204) => true,
                (true, 410) => json_revoked != Some(false),
                (true, 200 | 404) | (false, 200) => json_revoked == Some(true),
                _ => false,
            };
            ensure!(confirmed, "Share revocation not confirmed (HTTP {code})");
            Ok(())
        })
    }
}

#[cfg(unix)]
type FileStamp = (u64, Option<SystemTime>, bool, u64, u32);
#[cfg(not(unix))]
type FileStamp = (u64, Option<SystemTime>, bool);
type Providers = Vec<Arc<dyn ShareProvider>>;
type StampKey = (PathBuf, Option<FileStamp>);
#[derive(Clone, Default)]
pub(crate) struct ByoLoad {
    pub providers: Providers,
    pub failed: bool,
    pub unavailable_ids: HashSet<String>,
}
impl ByoLoad {
    pub(crate) fn is_unavailable(&self, id: &str) -> bool {
        self.failed || self.unavailable_ids.contains(id)
    }
}
#[derive(Default)]
struct ByoCache {
    entry: Option<(StampKey, ByoLoad)>,
    last_warn: Option<StampKey>,
    last_good: Option<StampKey>,
}
/// Per-`Core` BYO provider cache and publish-vs-mutation coordination state (leaf locks only).
#[derive(Default)]
pub(crate) struct ByoState {
    mutating: parking_lot::Mutex<Vec<String>>,
    generations: parking_lot::Mutex<HashMap<String, u64>>,
    cache: parking_lot::Mutex<ByoCache>,
    #[cfg(test)]
    storage: parking_lot::Mutex<Option<(PathBuf, Arc<dyn Secrets>)>>,
    #[cfg(test)]
    pub(crate) probe_timeout: parking_lot::Mutex<Option<Duration>>,
}
impl ByoState {
    pub(crate) fn snapshot_generations(&self) -> HashMap<String, u64> {
        self.generations.lock().clone()
    }
    pub(crate) fn provider_generation(&self, id: &str) -> u64 {
        self.generations.lock().get(id).copied().unwrap_or(0)
    }
    fn fence_write(&self, id: &str) {
        *self.generations.lock().entry(id.to_owned()).or_default() += 1;
        self.invalidate_cache();
    }
    pub(crate) fn ensure_publish_allowed(&self, id: &str, expected_gen: u64) -> Result<()> {
        let busy = self.mutating.lock().iter().any(|p| p == id);
        ensure!(
            !busy && self.provider_generation(id) == expected_gen,
            "Share provider configuration changed; retry publishing"
        );
        Ok(())
    }
    pub(crate) fn invalidate_cache(&self) {
        self.cache.lock().entry = None;
    }
    fn begin_mutation(&self, id: &str) -> ProviderMutationGuard<'_> {
        self.mutating.lock().push(id.to_owned());
        ProviderMutationGuard(self, id.to_owned())
    }
    #[cfg(test)]
    pub(crate) fn set_test_storage(&self, config_path: PathBuf, secrets: Arc<dyn Secrets>) {
        *self.storage.lock() = Some((config_path, secrets));
        *self.cache.lock() = ByoCache::default();
    }
    #[cfg(test)]
    pub(crate) fn has_cached_providers(&self) -> bool {
        self.cache.lock().entry.is_some()
    }
}
struct ProviderMutationGuard<'a>(&'a ByoState, String);
impl Drop for ProviderMutationGuard<'_> {
    fn drop(&mut self) {
        let mut list = self.0.mutating.lock();
        if let Some(pos) = list.iter().position(|x| x == &self.1) {
            list.remove(pos);
        }
    }
}
fn storage(core: &Core) -> (PathBuf, Arc<dyn Secrets>) {
    #[cfg(test)]
    if let Some(pair) = core.state.shares.byo.storage.lock().clone() {
        return pair;
    }
    (crate::config::file(), core.state.api_keys.secrets())
}
fn file_stamp(path: &Path) -> std::io::Result<StampKey> {
    let m = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok((path.to_path_buf(), None));
        }
        Err(e) => return Err(e),
    };
    let (mt, sym) = (m.modified().ok(), m.file_type().is_symlink());
    #[cfg(unix)]
    let meta = {
        use std::os::unix::fs::MetadataExt as _;
        (m.len(), mt, sym, m.ino(), m.mode())
    };
    #[cfg(not(unix))]
    let meta = (m.len(), mt, sym);
    Ok((path.to_path_buf(), Some(meta)))
}
/// Loads configured BYO HTTP share providers with file-stamp caching for parsed configs,
/// returning [`ByoLoad`] and notifying whenever a config edit changes or repairs providers.
pub(crate) fn load_providers_status(core: &Core) -> ByoLoad {
    let (config_path, secrets) = storage(core);
    let path = ShareProvidersFile::path_beside(&config_path);
    let byo = &core.state.shares.byo;
    let key = file_stamp(&path);
    if let Ok(ref k) = key
        && let Some((_, load)) = byo.cache.lock().entry.as_ref().filter(|(ck, _)| ck == k)
    {
        return load.clone();
    }
    let loaded = match &key {
        Ok((_, None)) => Ok(ByoLoad::default()),
        _ => ShareProvidersFile::load_from(&path)
            .and_then(|file| file.build_providers_status(&config_path, secrets)),
    };
    let (out, notify, warn_msg) = {
        let mut cache = byo.cache.lock();
        let (out, notify, msg) = match loaded {
            Ok(out) => {
                if let Ok(ref k) = key {
                    cache.entry = Some((k.clone(), out.clone()));
                }
                let changed = key
                    .as_ref()
                    .is_ok_and(|k| cache.last_good.replace(k.clone()).is_some_and(|p| p != *k));
                let recovered = !out.failed && cache.last_warn.take().is_some();
                let msg = out.failed.then(|| "invalid HTTP provider".to_owned());
                (out, changed || recovered, msg)
            }
            Err(err) => {
                cache.entry = None;
                let out = ByoLoad {
                    failed: true,
                    ..Default::default()
                };
                (out, false, Some(format!("{err:#}")))
            }
        };
        let warn_msg = msg.filter(|_| {
            let wkey = key.unwrap_or_else(|_| (path.clone(), None));
            cache.last_warn.replace(wkey.clone()).as_ref() != Some(&wkey)
        });
        (out, notify, warn_msg)
    };
    if let Some(msg) = warn_msg {
        tracing::warn!(path = %path.display(), error = %msg, "skipping BYO share providers");
    }
    if notify {
        shares::notify_providers_changed(core);
    }
    out
}
/// Safe wire projection of one configured BYO HTTP provider (never carries secret bytes).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ByoProviderView {
    pub id: String,
    pub kind: &'static str,
    pub label: String,
    pub url: String,
    pub auth_header: String,
    pub auth_scheme: String,
    pub auth_gated: bool,
    pub audience_label: Option<String>,
    pub effective_audience_label: String,
    pub has_secret: bool,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HttpProviderInput {
    id: String,
    label: String,
    url: String,
    auth_header: Option<String>,
    auth_scheme: Option<String>,
    auth_gated: Option<bool>,
    audience_label: Option<String>,
}
impl HttpProviderInput {
    fn into_config(self) -> HttpProviderConfig {
        HttpProviderConfig {
            id: self.id,
            label: self.label,
            url: self.url,
            auth_header: self.auth_header.unwrap_or_else(default_auth_header),
            auth_scheme: self.auth_scheme.unwrap_or_else(default_auth_scheme),
            auth_gated: self.auth_gated.unwrap_or(false),
            audience_label: self.audience_label,
            extra: toml::Table::new(),
        }
    }
}
#[derive(Deserialize)]
struct TestInput {
    id: Option<String>,
    config: Option<HttpProviderInput>,
    secret: Option<String>,
}
#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum ByoWorkflowInput {
    List,
    Create {
        config: HttpProviderInput,
        #[serde(default)]
        secret: Option<String>,
    },
    Save {
        config: HttpProviderInput,
        secret: Option<String>,
    },
    Delete {
        id: String,
    },
    Test(TestInput),
}
fn list_views(p: &Path, secrets: &dyn Secrets) -> Result<Vec<ByoProviderView>> {
    let file = ShareProvidersFile::load_from(&ShareProvidersFile::path_beside(p))?;
    let mut out = Vec::new();
    for e in &file.entries {
        let ProviderEntry::Http(c) = e else { continue };
        let has_secret = read_secret(secrets, p, c)
            .unwrap_or_else(|err| {
                tracing::warn!(provider = %c.id, error = %redact_err(&err, &[]), "secret inspect failed");
                None
            })
            .is_some();
        out.push(ByoProviderView {
            id: c.id.clone(),
            kind: "http",
            label: c.label.clone(),
            url: c.url.clone(),
            auth_header: c.auth_header.clone(),
            auth_scheme: c.auth_scheme.clone(),
            auth_gated: c.auth_gated,
            audience_label: c.audience_label.clone(),
            effective_audience_label: c.effective_audience_label().into(),
            has_secret,
        });
    }
    Ok(out)
}
fn resolve_test(
    p: &Path,
    sec: &dyn Secrets,
    req: TestInput,
) -> Result<(HttpProviderConfig, Option<Zeroizing<String>>)> {
    let load = || ShareProvidersFile::load_from(&ShareProvidersFile::path_beside(p));
    match (req.id, req.config, req.secret.map(Zeroizing::new)) {
        (Some(id), None, None) => {
            let norm = normalize_id(&id)?;
            ensure_not_reserved(&norm)?;
            let cfg = load()?
                .find_http(&norm)
                .cloned()
                .ok_or_else(|| anyhow!("Unknown share provider {norm:?}"))?;
            let tok = read_secret(sec, p, &cfg)?;
            Ok((cfg, tok))
        }
        (None, Some(input), secret) => {
            let mut cfg = input.into_config();
            cfg.validate_and_normalize()?;
            ensure_not_reserved(&cfg.id)?;
            let tok = match secret {
                Some(s) => non_empty(Some(&s)).map(|t| Zeroizing::new(t.to_owned())),
                None if load()?
                    .find_http(&cfg.id)
                    .is_some_and(|e| canonical_dest(e).is_ok_and(|d| d == cfg.url)) =>
                {
                    read_secret(sec, p, &cfg)?
                }
                None => None,
            };
            Ok((cfg, tok))
        }
        _ => bail!("Invalid share_byo request payload"),
    }
}
/// Local-user-only workflow handler for the generic `share_byo` operation.
pub(crate) async fn handle_workflow(core: &Core, input: Value) -> Result<Value> {
    let req: ByoWorkflowInput =
        serde_json::from_value(input).map_err(|_| anyhow!("Invalid share_byo request payload"))?;
    let (path, sec) = storage(core);
    if let ByoWorkflowInput::Test(t) = req {
        let (p2, s2) = (path.clone(), sec.clone());
        let (cfg, tok) =
            tokio::task::spawn_blocking(move || resolve_test(&p2, s2.as_ref(), t)).await??;
        let provider = HttpByoShareProvider::new(cfg, path, sec)?;
        #[cfg(test)]
        let provider = match *core.state.shares.byo.probe_timeout.lock() {
            Some(t) => provider.with_timeout(t),
            None => provider,
        };
        return Ok(json!({ "ok": true, "status": provider.probe_with_secret(tok).await? }));
    }
    let bg = core.clone();
    let (res, changed) = tokio::task::spawn_blocking(move || {
        let mut changed = None;
        let with = |cb: &mut dyn FnMut(&Store) -> Result<()>| cb(&bg.state.store.lock());
        let is_create = matches!(req, ByoWorkflowInput::Create { .. });
        let res: Result<Value> = (|| match req {
            ByoWorkflowInput::List => Ok(json!({ "providers": list_views(&path, sec.as_ref())? })),
            ByoWorkflowInput::Create { config, secret }
            | ByoWorkflowInput::Save { config, secret } => {
                let tok = secret.map(Zeroizing::new);
                let raw = tok.as_deref().map(String::as_str);
                let c = Some((&bg.state.shares.byo, &mut changed));
                let cfg = config.into_config();
                let saved =
                    save_provider_inner(&path, sec.as_ref(), &with, cfg, raw, is_create, c)?;
                let views = list_views(&path, sec.as_ref())?;
                let v = views.iter().find(|x| x.id == saved.id).context("Missing")?;
                Ok(json!({ "provider": v, "providers": views }))
            }
            ByoWorkflowInput::Delete { id } => {
                let norm = normalize_id(&id)?;
                let byo = Some(&bg.state.shares.byo);
                if delete_provider_inner(&path, sec.as_ref(), &with, &norm, byo)? {
                    changed = Some(norm.clone());
                }
                Ok(json!({ "deleted": norm, "providers": list_views(&path, sec.as_ref())? }))
            }
            ByoWorkflowInput::Test { .. } => unreachable!(),
        })();
        (res, changed)
    })
    .await?;
    if let Some(id) = changed {
        core.state.shares.byo.invalidate_cache();
        let ev = json!({ "host": core.state.host, "providerId": id });
        let _ = core.emit(shares::EVENT, ev);
        shares::notify_providers_changed(core);
    }
    res
}
