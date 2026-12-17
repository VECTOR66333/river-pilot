//! Signed static HTTPS CDN channel pointer publisher and reconciler (`river-pilot-installer cdn-pointer reconcile`).
//!
//! Shares [`CdnPointerBody`], [`SUPPORTED_SCHEMA_VERSION`], and minisign
//! verification directly with [`crate::cdn_pointer`] so publisher and client
//! share one schema and one verifier.
//!
//! ## Invariants
//! 1. **Signs only what GitHub already names:** resolves `river-pilot/latest`
//!    (`release`) or `river-pilot/main` (`main`) from GitHub Releases, verifies
//!    that build's `SHA256SUMS` + `SHA256SUMS.sig` against committed
//!    `updater.pub`, verifies `latest.json`'s SHA-256 and `build_id`, and binds
//!    `manifest_url` strictly to that exact verified `latest.json` asset.
//! 2. **Daily refresh, not constant signing:** sets a 24-hour `expires_at` and
//!    skips touching `TAURI_SIGNING_PRIVATE_KEY` or GCS when GCS already holds
//!    a valid `updater.pub`-verified pointer matching GitHub with at least 6
//!    hours remaining.
//! 3. **Withdraws on any doubt (generation-safe):** on verification, signing,
//!    upload (HTTP or transport), or GitHub-404 failure, deletes
//!    `{prefix}/{channel}.json` and `{prefix}/{channel}.json.minisig`
//!    conditionally via `ifGenerationMatch` so clients fall back cleanly to
//!    GitHub without a losing concurrent writer ever deleting a winning
//!    writer's complete pair. Transient GitHub 5xx outages keep a valid live
//!    GCS pointer intact.

use std::{
    collections::HashMap,
    fmt,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use reqwest::{
    StatusCode,
    header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, USER_AGENT},
};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use tracing::{info, warn};
use url::Url;

use crate::{
    cdn_pointer::{self, CdnPointerBody, SUPPORTED_SCHEMA_VERSION, verify_detached_minisign},
    process,
    release::{self, PUBLIC_KEY_PLACEHOLDER},
    state::{Build, BuildId, Channel},
};

pub(crate) const DEFAULT_TTL_SECS: u64 = 24 * 3600;
pub(crate) const REFRESH_WINDOW_SECS: u64 = 6 * 3600;
/// Maximum age of a per-channel GCS coordination lease before a successor may
/// conditionally steal it via `ifGenerationMatch` after a crashed writer.
const LOCK_TTL_SECS: u64 = 5 * 60;
const CACHE_CONTROL: &str = "public, max-age=60, must-revalidate";
const HTTP_TIMEOUT: Duration = Duration::from_secs(30);
const SIGN_TIMEOUT: Duration = Duration::from_secs(30);
const GITHUB_API_VERSION_HEADER: &str = "X-GitHub-Api-Version";
const GITHUB_API_VERSION: &str = "2022-11-28";

static TEMP_DIR_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Debug)]
pub(crate) struct PublishError {
    pub message: String,
    pub status_code: Option<u16>,
    /// True for transient transport/timeout/5xx/429 failures where keeping a
    /// valid live CDN pointer is safer than withdrawing during an upstream blip.
    pub transient: bool,
}

impl PublishError {
    fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            status_code: None,
            transient: false,
        }
    }

    fn transient(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            status_code: None,
            transient: true,
        }
    }

    fn http(status: u16, message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            status_code: Some(status),
            transient: status >= 500 || status == 429 || status == 408,
        }
    }
}

impl fmt::Display for PublishError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for PublishError {}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct GitHubAsset {
    pub name: String,
    pub url: String,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct GitHubRelease {
    pub tag_name: String,
    #[serde(default)]
    pub draft: bool,
    #[serde(default)]
    pub body: Option<String>,
    #[serde(default)]
    pub assets: Vec<GitHubAsset>,
}

pub(crate) trait GitHubApi {
    fn repo(&self) -> &str;
    fn get_release_by_tag(&self, tag: &str) -> std::result::Result<GitHubRelease, PublishError>;
    fn download_asset(&self, asset_url: &str) -> std::result::Result<Vec<u8>, PublishError>;
}

pub(crate) trait GcsStore {
    fn get_object(
        &self,
        name: &str,
    ) -> std::result::Result<Option<(Vec<u8>, String)>, PublishError>;
    fn put_object(
        &self,
        name: &str,
        data: &[u8],
        content_type: &str,
        if_generation_match: &str,
    ) -> std::result::Result<String, PublishError>;
    fn delete_object(
        &self,
        name: &str,
        if_generation_match: Option<&str>,
    ) -> std::result::Result<(), PublishError>;
}

pub(crate) trait Signer {
    fn sign(&self, payload: &[u8]) -> std::result::Result<Vec<u8>, PublishError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ReconcileOutcome {
    Noop,
    Published,
}

#[derive(Debug, Clone)]
struct GitHubChannelState {
    build_id: BuildId,
    build_timestamp: Option<u64>,
    manifest_url: String,
    build_tag: String,
}

#[derive(Debug, Deserialize)]
struct ChannelBody {
    build_id: String,
    manifest_url: String,
    #[serde(default)]
    build_timestamp: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct ReleaseManifestSummary {
    build_id: String,
    #[serde(default)]
    build_timestamp: Option<u64>,
}

struct PrivateTempDir {
    path: PathBuf,
}

impl PrivateTempDir {
    fn create(prefix: &str) -> std::result::Result<Self, PublishError> {
        let base = std::env::temp_dir();
        for _ in 0..32 {
            let seq = TEMP_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
            let now_nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |d| d.as_nanos());
            let path = base.join(format!("{prefix}-{}-{seq}-{now_nanos}", std::process::id()));
            #[cfg(unix)]
            let builder = {
                use std::os::unix::fs::DirBuilderExt;
                let mut builder = std::fs::DirBuilder::new();
                builder.mode(0o700);
                builder
            };
            #[cfg(not(unix))]
            let builder = std::fs::DirBuilder::new();
            match builder.create(&path) {
                Ok(()) => return Ok(Self { path }),
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(err) => {
                    return Err(PublishError::new(format!(
                        "creating private signing directory {}: {err}",
                        path.display()
                    )));
                }
            }
        }
        Err(PublishError::new(
            "exhausted retries creating private signing directory",
        ))
    }
}

impl Drop for PrivateTempDir {
    fn drop(&mut self) {
        let _ = fs_err::remove_dir_all(&self.path);
    }
}

/// Signs detached `.minisig` files using the `minisign` CLI and immediately
/// self-verifies the result in-process against `pinned_pub_key`.
pub(crate) struct MinisignCliSigner {
    secret_key_raw: String,
    password: String,
    pinned_pub_key: String,
}

impl MinisignCliSigner {
    pub(crate) fn new(secret_key_raw: String, password: String, pinned_pub_key: String) -> Self {
        Self {
            secret_key_raw,
            password,
            pinned_pub_key,
        }
    }
}

impl Signer for MinisignCliSigner {
    fn sign(&self, payload: &[u8]) -> std::result::Result<Vec<u8>, PublishError> {
        let secret_bytes = decode_minisign_secret(&self.secret_key_raw)?;
        let dir = PrivateTempDir::create("rp-cdn-sign")?;
        let msg_path = dir.path.join("channel.json");
        let sig_path = dir.path.join("channel.json.minisig");
        let key_path = dir.path.join("updater.key");
        fs_err::write(&msg_path, payload)
            .map_err(|e| PublishError::new(format!("writing pointer payload for signing: {e}")))?;
        write_private_file(&key_path, &secret_bytes)?;

        #[expect(
            clippy::disallowed_methods,
            reason = "run to completion: minisign signs one local pointer file and exits under process::output_with_input timeout"
        )]
        let mut cmd = Command::new("minisign");
        cmd.args(["-S", "-s"])
            .arg(&key_path)
            .arg("-m")
            .arg(&msg_path)
            .arg("-x")
            .arg(&sig_path);
        let input = format!("{}\n", self.password);
        process::output_with_input(cmd, input.as_bytes(), SIGN_TIMEOUT)
            .map_err(|e| PublishError::new(format!("minisign signing failed: {e:#}")))?;
        let sig_bytes = fs_err::read(&sig_path)
            .map_err(|e| PublishError::new(format!("reading generated .minisig: {e}")))?;
        let sig_text = std::str::from_utf8(&sig_bytes)
            .map_err(|e| PublishError::new(format!("generated .minisig is not UTF-8: {e}")))?;
        verify_detached_minisign(payload, sig_text, &[self.pinned_pub_key.as_str()], true)
            .map_err(|e| PublishError::new(format!("self-verifying generated .minisig: {e:#}")))?;
        Ok(sig_bytes)
    }
}

fn write_private_file(path: &Path, bytes: &[u8]) -> std::result::Result<(), PublishError> {
    #[cfg(unix)]
    {
        use std::{io::Write, os::unix::fs::OpenOptionsExt};
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .map_err(|e| PublishError::new(format!("creating {}: {e}", path.display())))?;
        file.write_all(bytes)
            .map_err(|e| PublishError::new(format!("writing {}: {e}", path.display())))?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        fs_err::write(path, bytes)
            .map_err(|e| PublishError::new(format!("writing {}: {e}", path.display())))
    }
}

fn decode_minisign_secret(raw: &str) -> std::result::Result<Vec<u8>, PublishError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(PublishError::new("TAURI_SIGNING_PRIVATE_KEY is empty"));
    }
    if trimmed.starts_with("untrusted comment:") {
        return Ok(format!("{trimmed}\n").into_bytes());
    }
    STANDARD
        .decode(trimmed)
        .map_err(|e| PublishError::new(format!("decoding TAURI_SIGNING_PRIVATE_KEY base64: {e}")))
}

fn load_updater_pub_b64(pub_path: &Path) -> std::result::Result<String, PublishError> {
    let raw = fs_err::read_to_string(pub_path)
        .map_err(|e| PublishError::new(format!("reading {}: {e}", pub_path.display())))?;
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == PUBLIC_KEY_PLACEHOLDER {
        return Err(PublishError::new(format!(
            "{} contains no real updater public key",
            pub_path.display()
        )));
    }
    if trimmed.starts_with("untrusted comment:") {
        return Ok(STANDARD.encode(format!("{trimmed}\n")));
    }
    // Validate base64 and minisign format upfront.
    let decoded = release::decode_text(trimmed)
        .map_err(|e| PublishError::new(format!("decoding {}: {e:#}", pub_path.display())))?;
    minisign_verify::PublicKey::decode(&decoded)
        .map_err(|e| PublishError::new(format!("parsing {}: {e}", pub_path.display())))?;
    Ok(trimmed.to_owned())
}

fn build_release_tag(channel: Channel, build_id: &BuildId) -> String {
    crate::flavor::current().build_release_tag(&Build {
        id: build_id.clone(),
        channel,
    })
}

fn parse_sha256sums(text: &str) -> std::result::Result<HashMap<String, String>, PublishError> {
    let mut entries = HashMap::new();
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let mut parts = line.split_whitespace();
        let Some(digest) = parts.next() else {
            continue;
        };
        let rest = line[digest.len()..].trim_start();
        if rest.is_empty() {
            return Err(PublishError::new(format!(
                "malformed SHA256SUMS line: {line:?}"
            )));
        }
        let digest_lower = digest.to_ascii_lowercase();
        if digest_lower.len() != 64 || !digest_lower.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(PublishError::new(format!(
                "invalid SHA-256 digest in SHA256SUMS: {digest:?}"
            )));
        }
        let name = rest.trim_start_matches('*').trim().to_owned();
        entries.insert(name, digest_lower);
    }
    Ok(entries)
}

fn hex_sha256(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

fn read_github_channel(
    gh: &dyn GitHubApi,
    channel: Channel,
) -> std::result::Result<GitHubChannelState, PublishError> {
    let pointer_tag = channel.pointer_tag();
    let release = gh.get_release_by_tag(&pointer_tag)?;
    let raw_body = release.body.as_deref().unwrap_or("");
    let body: ChannelBody = serde_json::from_str(raw_body).map_err(|e| {
        PublishError::new(format!("invalid JSON in {pointer_tag} release body: {e}"))
    })?;
    let build_id = BuildId::parse(&body.build_id)
        .map_err(|e| PublishError::new(format!("invalid build_id in {pointer_tag}: {e:#}")))?;
    if let Some(ts) = body.build_timestamp
        && ts == 0
    {
        return Err(PublishError::new(format!(
            "invalid zero build_timestamp in {pointer_tag}"
        )));
    }
    release::parse_asset_target(&body.manifest_url, gh.repo()).map_err(|e| {
        PublishError::new(format!(
            "manifest_url {:?} in {pointer_tag} rejected: {e:#}",
            body.manifest_url
        ))
    })?;
    let build_tag = build_release_tag(channel, &build_id);
    Ok(GitHubChannelState {
        build_id,
        build_timestamp: body.build_timestamp,
        manifest_url: body.manifest_url,
        build_tag,
    })
}

fn verify_github_release(
    gh: &dyn GitHubApi,
    gh_state: &GitHubChannelState,
    pinned_pub_key: &str,
) -> std::result::Result<(), PublishError> {
    let rel = gh.get_release_by_tag(&gh_state.build_tag)?;
    if rel.tag_name != gh_state.build_tag {
        return Err(PublishError::new(format!(
            "GitHub release tag {:?} does not match expected {}",
            rel.tag_name, gh_state.build_tag
        )));
    }
    if rel.draft {
        return Err(PublishError::new(format!(
            "refusing to sign draft release {}",
            gh_state.build_tag
        )));
    }
    let find_asset = |name: &str| -> std::result::Result<&GitHubAsset, PublishError> {
        rel.assets.iter().find(|a| a.name == name).ok_or_else(|| {
            PublishError::new(format!(
                "release {} is missing asset {name:?}",
                gh_state.build_tag
            ))
        })
    };
    let sums_asset = find_asset("SHA256SUMS")?;
    let sums_sig_asset = find_asset("SHA256SUMS.sig")?;
    let latest_asset = find_asset("latest.json")?;

    let sums_bytes = gh.download_asset(&sums_asset.url)?;
    let sums_sig_bytes = gh.download_asset(&sums_sig_asset.url)?;
    let sums_sig_text = std::str::from_utf8(&sums_sig_bytes)
        .map_err(|e| PublishError::new(format!("SHA256SUMS.sig is not UTF-8: {e}")))?;
    verify_detached_minisign(&sums_bytes, sums_sig_text, &[pinned_pub_key], true).map_err(|e| {
        PublishError::new(format!(
            "{} SHA256SUMS signature verification failed: {e:#}",
            gh_state.build_tag
        ))
    })?;

    let sums_text = std::str::from_utf8(&sums_bytes)
        .map_err(|e| PublishError::new(format!("SHA256SUMS is not UTF-8: {e}")))?;
    let sums = parse_sha256sums(sums_text)?;
    let expected_sha = sums.get("latest.json").ok_or_else(|| {
        PublishError::new(format!(
            "{} SHA256SUMS has no latest.json entry",
            gh_state.build_tag
        ))
    })?;

    // Bind `manifest_url` strictly to THIS verified `latest.json` asset.
    let expected_direct = format!(
        "https://github.com/{}/releases/download/{}/latest.json",
        gh.repo(),
        gh_state.build_tag
    );
    if gh_state.manifest_url != expected_direct && gh_state.manifest_url != latest_asset.url {
        return Err(PublishError::new(format!(
            "{} manifest_url {:?} does not reference verified latest.json asset",
            gh_state.build_tag, gh_state.manifest_url
        )));
    }

    let manifest_bytes = gh.download_asset(&latest_asset.url)?;
    let actual_sha = hex_sha256(&manifest_bytes);
    if &actual_sha != expected_sha {
        return Err(PublishError::new(format!(
            "{} latest.json SHA-256 mismatch (expected {expected_sha}, got {actual_sha})",
            gh_state.build_tag
        )));
    }
    let manifest: ReleaseManifestSummary =
        serde_json::from_slice(&manifest_bytes).map_err(|e| {
            PublishError::new(format!("parsing {} latest.json: {e}", gh_state.build_tag))
        })?;
    if manifest.build_id != gh_state.build_id.as_str() {
        return Err(PublishError::new(format!(
            "{} latest.json build_id {:?} != pointer build_id {}",
            gh_state.build_tag, manifest.build_id, gh_state.build_id
        )));
    }
    if let (Some(ptr_ts), Some(man_ts)) = (gh_state.build_timestamp, manifest.build_timestamp)
        && ptr_ts != man_ts
    {
        return Err(PublishError::new(format!(
            "{} latest.json build_timestamp {man_ts} != pointer build_timestamp {ptr_ts}",
            gh_state.build_tag
        )));
    }
    Ok(())
}

/// Returns `Some(remaining_ttl_secs)` when `(json_bytes, sig_bytes)` is a valid
/// `updater.pub`-verified, unexpired pointer matching `gh_state` on `channel`/`repo`.
fn gcs_pointer_remaining_ttl(
    json_bytes: &[u8],
    sig_bytes: &[u8],
    pinned_pub_key: &str,
    channel: Channel,
    repo: &str,
    gh_state: &GitHubChannelState,
    now_secs: u64,
) -> Option<u64> {
    let sig_text = std::str::from_utf8(sig_bytes).ok()?;
    cdn_pointer::verify_and_parse_pointer(
        json_bytes,
        sig_text,
        &[pinned_pub_key],
        channel,
        repo,
        now_secs,
    )
    .ok()?;
    let body = serde_json::from_slice::<CdnPointerBody>(json_bytes).ok()?;
    let matches = body.schema_version == SUPPORTED_SCHEMA_VERSION
        && body.channel == channel.name()
        && body.repository == repo
        && body.build_id == gh_state.build_id.as_str()
        && body.github_channel_build == gh_state.build_id.as_str()
        && body.build_timestamp == gh_state.build_timestamp
        && body.manifest_url == gh_state.manifest_url;
    if !matches || body.expires_at <= now_secs {
        return None;
    }
    Some(body.expires_at - now_secs)
}

/// Acquires a per-channel GCS lease (`{prefix}/.{channel}.lock`) via
/// `ifGenerationMatch` so concurrent writers (e.g. `river-pilot.yml` and
/// `river-pilot-cdn-reconcile.yml`) never observe torn `(json, sig)` pairs or
/// clobber each other's uploads. A lease older than [`LOCK_TTL_SECS`] is stolen
/// conditionally via its observed generation.
fn acquire_channel_lock(
    gcs: &dyn GcsStore,
    lock_obj: &str,
    now_secs: u64,
) -> std::result::Result<String, PublishError> {
    let lease_body = format!("{now_secs}\n");
    let expected_gen = match gcs.get_object(lock_obj)? {
        None => "0".to_owned(),
        Some((bytes, existing_gen)) => {
            let held_at = std::str::from_utf8(&bytes)
                .ok()
                .and_then(|s| s.trim().parse::<u64>().ok())
                .unwrap_or(0);
            if held_at > 0 && now_secs.saturating_sub(held_at) < LOCK_TTL_SECS {
                return Err(PublishError::http(
                    412,
                    format!(
                        "CDN pointer lease {lock_obj} is actively held (acquired at {held_at}); skipping concurrent run"
                    ),
                ));
            }
            existing_gen
        }
    };
    gcs.put_object(
        lock_obj,
        lease_body.as_bytes(),
        "text/plain; charset=utf-8",
        &expected_gen,
    )
}

/// Verifies we still own `lock_obj` at `lock_gen` and extends its lease
/// timestamp before any mutating write or withdrawal. Returns the updated
/// generation on success, or HTTP 412 if a successor stole the lease.
fn renew_channel_lock(
    gcs: &dyn GcsStore,
    lock_obj: &str,
    lock_gen: &str,
    now_secs: u64,
) -> std::result::Result<String, PublishError> {
    let lease_body = format!("{now_secs}\n");
    gcs.put_object(
        lock_obj,
        lease_body.as_bytes(),
        "text/plain; charset=utf-8",
        lock_gen,
    )
}

fn gcs_object_metadata_json(name: &str, content_type: &str) -> String {
    serde_json::json!({
        "name": name,
        "contentType": content_type,
        "cacheControl": CACHE_CONTROL,
    })
    .to_string()
}

fn build_pointer_payload(
    channel: Channel,
    repo: &str,
    gh_state: &GitHubChannelState,
    now_secs: u64,
    ttl_secs: u64,
) -> std::result::Result<Vec<u8>, PublishError> {
    let body = CdnPointerBody {
        schema_version: SUPPORTED_SCHEMA_VERSION,
        channel: channel.name().to_owned(),
        repository: repo.to_owned(),
        build_id: gh_state.build_id.as_str().to_owned(),
        build_timestamp: gh_state.build_timestamp,
        manifest_url: gh_state.manifest_url.clone(),
        github_channel_build: gh_state.build_id.as_str().to_owned(),
        published_at: now_secs,
        expires_at: now_secs.saturating_add(ttl_secs),
    };
    let mut bytes = serde_json::to_vec(&body)
        .map_err(|e| PublishError::new(format!("serializing CDN pointer JSON: {e}")))?;
    bytes.push(b'\n');
    Ok(bytes)
}

fn withdraw_channel_best_effort(
    gcs: &dyn GcsStore,
    prefix: &str,
    channel: Channel,
    json_gen: Option<&str>,
    sig_gen: Option<&str>,
) -> bool {
    let json_obj = format!("{prefix}/{}.json", channel.name());
    let sig_obj = format!("{prefix}/{}.json.minisig", channel.name());
    let mut ok = true;
    if let Some(generation) = json_gen
        && let Err(err) = gcs.delete_object(&json_obj, Some(generation))
    {
        warn!(channel = channel.name(), error = %err, "conditional GCS delete of pointer JSON failed");
        ok = false;
    }
    if let Some(generation) = sig_gen
        && let Err(err) = gcs.delete_object(&sig_obj, Some(generation))
    {
        warn!(channel = channel.name(), error = %err, "conditional GCS delete of pointer .minisig failed");
        ok = false;
    }
    ok
}

/// Renews the channel lease when possible, then conditionally withdraws ONLY
/// the observed stale `(existing_json_gen, existing_sig_gen)` objects via
/// `ifGenerationMatch`.
/// - Renewal `Ok(next)` -> updates `*lock_gen` and withdraws.
/// - Renewal `Err(412)` -> a successor stole the lease; skips deletion so the
///   successor's objects stay untouched.
/// - Renewal non-412 error (e.g. transient POST timeout) -> our observed
///   generations are still known-stale and safe to delete conditionally via
///   `ifGenerationMatch` (if a successor already replaced either object, GCS
///   rejects the delete with 412 and leaves the successor intact).
#[expect(
    clippy::too_many_arguments,
    reason = "explicit injected lease and generation parameters keep withdrawal pure and testable"
)]
fn withdraw_observed_if_not_preempted(
    gcs: &dyn GcsStore,
    prefix: &str,
    channel: Channel,
    lock_obj: &str,
    lock_gen: &mut String,
    clock: &dyn Fn() -> u64,
    existing_json_gen: Option<&str>,
    existing_sig_gen: Option<&str>,
) -> bool {
    match renew_channel_lock(gcs, lock_obj, lock_gen, clock()) {
        Ok(next_lock) => *lock_gen = next_lock,
        Err(err) if err.status_code == Some(412) => return false,
        Err(err) => {
            warn!(
                channel = channel.name(),
                error = %err,
                "lease renewal failed with non-412 error; attempting generation-conditional withdrawal of observed stale pointer"
            );
        }
    }
    withdraw_channel_best_effort(gcs, prefix, channel, existing_json_gen, existing_sig_gen)
}

#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "explicit injected dependencies keep reconciliation pure and unit-testable"
)]
fn reconcile_channel(
    gh: &dyn GitHubApi,
    gcs: &dyn GcsStore,
    signer: &dyn Signer,
    prefix: &str,
    channel: Channel,
    pinned_pub_key: &str,
    now_secs: u64,
    ttl_secs: u64,
    refresh_window_secs: u64,
) -> std::result::Result<ReconcileOutcome, PublishError> {
    reconcile_channel_with_clock(
        gh,
        gcs,
        signer,
        prefix,
        channel,
        pinned_pub_key,
        &|| now_secs,
        ttl_secs,
        refresh_window_secs,
    )
}

#[expect(
    clippy::too_many_arguments,
    reason = "explicit injected dependencies keep reconciliation pure and unit-testable"
)]
fn reconcile_channel_with_clock(
    gh: &dyn GitHubApi,
    gcs: &dyn GcsStore,
    signer: &dyn Signer,
    prefix: &str,
    channel: Channel,
    pinned_pub_key: &str,
    clock: &dyn Fn() -> u64,
    ttl_secs: u64,
    refresh_window_secs: u64,
) -> std::result::Result<ReconcileOutcome, PublishError> {
    // Fast read-only no-op check: if GCS already holds a cryptographically valid,
    // matching pointer with >= `refresh_window_secs` remaining and no writer
    // lease is active, return immediately with zero GCS writes and zero signing
    // key touches.
    let lock_obj = format!("{prefix}/.{}.lock", channel.name());
    let json_obj = format!("{prefix}/{}.json", channel.name());
    let sig_obj = format!("{prefix}/{}.json.minisig", channel.name());
    let check_now = clock();
    if gcs.get_object(&lock_obj)?.is_none()
        && let (Some((json_bytes, _)), Some((sig_bytes, _))) =
            (gcs.get_object(&json_obj)?, gcs.get_object(&sig_obj)?)
        && let Ok(gh_state) = read_github_channel(gh, channel)
        && let Some(remaining) = gcs_pointer_remaining_ttl(
            &json_bytes,
            &sig_bytes,
            pinned_pub_key,
            channel,
            gh.repo(),
            &gh_state,
            check_now,
        )
        && remaining >= refresh_window_secs
    {
        info!(
            channel = channel.name(),
            build = %gh_state.build_id,
            remaining,
            refresh_window_secs,
            "CDN pointer already matches GitHub with sufficient TTL remaining; no-op"
        );
        return Ok(ReconcileOutcome::Noop);
    }

    let mut lock_gen = acquire_channel_lock(gcs, &lock_obj, clock())?;
    let result = reconcile_channel_locked(
        gh,
        gcs,
        signer,
        prefix,
        channel,
        pinned_pub_key,
        &lock_obj,
        &mut lock_gen,
        clock,
        ttl_secs,
        refresh_window_secs,
    );
    if let Err(err) = gcs.delete_object(&lock_obj, Some(&lock_gen)) {
        warn!(channel = channel.name(), error = %err, "releasing CDN pointer lease failed");
    }
    result
}

#[expect(
    clippy::too_many_arguments,
    reason = "explicit injected dependencies keep reconciliation pure and unit-testable"
)]
fn reconcile_channel_locked(
    gh: &dyn GitHubApi,
    gcs: &dyn GcsStore,
    signer: &dyn Signer,
    prefix: &str,
    channel: Channel,
    pinned_pub_key: &str,
    lock_obj: &str,
    lock_gen: &mut String,
    clock: &dyn Fn() -> u64,
    ttl_secs: u64,
    refresh_window_secs: u64,
) -> std::result::Result<ReconcileOutcome, PublishError> {
    let json_obj = format!("{prefix}/{}.json", channel.name());
    let sig_obj = format!("{prefix}/{}.json.minisig", channel.name());

    let existing_json = gcs.get_object(&json_obj)?;
    let existing_sig = gcs.get_object(&sig_obj)?;
    let json_gen = existing_json
        .as_ref()
        .map_or("0", |(_, generation)| generation.as_str());
    let sig_gen = existing_sig
        .as_ref()
        .map_or("0", |(_, generation)| generation.as_str());
    let existing_json_gen = existing_json
        .as_ref()
        .map(|(_, generation)| generation.as_str());
    let existing_sig_gen = existing_sig
        .as_ref()
        .map(|(_, generation)| generation.as_str());

    let gh_state = match read_github_channel(gh, channel) {
        Ok(state) => state,
        Err(err) => {
            // Withdraw the stale generation we observed on authoritative
            // failures (HTTP 404 or invalid/corrupt channel metadata). Keep a
            // valid live CDN pointer intact only during transient GitHub
            // 5xx/429/transport outages.
            if !err.transient && (existing_json_gen.is_some() || existing_sig_gen.is_some()) {
                let withdrew = withdraw_observed_if_not_preempted(
                    gcs,
                    prefix,
                    channel,
                    lock_obj,
                    lock_gen,
                    clock,
                    existing_json_gen,
                    existing_sig_gen,
                );
                if withdrew {
                    warn!(
                        channel = channel.name(),
                        error = %err,
                        "GitHub channel pointer missing or invalid; withdrew stale CDN pointer"
                    );
                }
            }
            return Err(err);
        }
    };

    let now_secs = clock();
    let matching_remaining = match (&existing_json, &existing_sig) {
        (Some((json_bytes, _)), Some((sig_bytes, _))) => gcs_pointer_remaining_ttl(
            json_bytes,
            sig_bytes,
            pinned_pub_key,
            channel,
            gh.repo(),
            &gh_state,
            now_secs,
        ),
        _ => None,
    };
    if let Some(remaining) = matching_remaining
        && remaining >= refresh_window_secs
    {
        info!(
            channel = channel.name(),
            build = %gh_state.build_id,
            remaining,
            refresh_window_secs,
            "CDN pointer already matches GitHub with sufficient TTL remaining; no-op"
        );
        return Ok(ReconcileOutcome::Noop);
    }

    let (payload, sig) = match verify_github_release(gh, &gh_state, pinned_pub_key)
        .and_then(|()| build_pointer_payload(channel, gh.repo(), &gh_state, now_secs, ttl_secs))
        .and_then(|payload| {
            let sig = signer.sign(&payload)?;
            Ok((payload, sig))
        }) {
        Ok(pair) => pair,
        Err(err) => {
            // When refreshing an already-matching, unexpired pointer and GitHub
            // fails transiently (5xx/429/timeout), preserve the valid live CDN
            // pointer rather than knocking clients back onto GitHub during an
            // upstream outage. Otherwise withdraw stale observed generations.
            if !(matching_remaining.is_some() && err.transient) {
                let withdrew = withdraw_observed_if_not_preempted(
                    gcs,
                    prefix,
                    channel,
                    lock_obj,
                    lock_gen,
                    clock,
                    existing_json_gen,
                    existing_sig_gen,
                );
                if withdrew {
                    warn!(
                        channel = channel.name(),
                        error = %err,
                        "verification or signing failed; withdrew stale CDN pointer"
                    );
                }
            }
            return Err(err);
        }
    };

    // Fence and extend the lease immediately before writing the pointer JSON:
    // - HTTP 412 means a successor stole our lease; abort untouched.
    // - Any non-412 transport/HTTP error while our observed pointer is stale or
    //   diverged withdraws ONLY our observed stale generations via
    //   `ifGenerationMatch` (while preserving an unexpired matching pointer on
    //   transient errors during daily refresh).
    match renew_channel_lock(gcs, lock_obj, lock_gen, clock()) {
        Ok(next_lock) => *lock_gen = next_lock,
        Err(err) => {
            if err.status_code != Some(412)
                && !(matching_remaining.is_some() && err.transient)
                && (existing_json_gen.is_some() || existing_sig_gen.is_some())
            {
                let withdrew = withdraw_channel_best_effort(
                    gcs,
                    prefix,
                    channel,
                    existing_json_gen,
                    existing_sig_gen,
                );
                if withdrew {
                    warn!(
                        channel = channel.name(),
                        error = %err,
                        "pre-publish lease renewal failed; withdrew stale CDN pointer"
                    );
                }
            }
            return Err(err);
        }
    }

    let new_json_gen = match gcs.put_object(&json_obj, &payload, "application/json", json_gen) {
        Ok(generation) => generation,
        Err(err) => {
            // HTTP 412 means a concurrent writer won the race; leave the winner intact.
            // Any other HTTP or transport error withdraws the stale generation we
            // observed unless we have been preempted by a 412 lease renewal.
            if err.status_code != Some(412) {
                let withdrew = withdraw_observed_if_not_preempted(
                    gcs,
                    prefix,
                    channel,
                    lock_obj,
                    lock_gen,
                    clock,
                    existing_json_gen,
                    existing_sig_gen,
                );
                if withdrew {
                    warn!(
                        channel = channel.name(),
                        error = %err,
                        "JSON upload failed; withdrew stale CDN pointer"
                    );
                }
            }
            return Err(err);
        }
    };

    // Fence and extend the lease again right before uploading `.minisig`:
    // - Always roll back ONLY our own `new_json_gen` via `ifGenerationMatch`
    //   (no-op if a successor already replaced JSON; cleans up our unpaired JSON
    //   if it has not written yet).
    // - On non-412 renewal failures (not preempted), also withdraw the stale
    //   `existing_sig_gen` conditionally so an old signature never remains alone.
    match renew_channel_lock(gcs, lock_obj, lock_gen, clock()) {
        Ok(next_lock) => *lock_gen = next_lock,
        Err(err) => {
            let sig_to_withdraw = if err.status_code == Some(412) {
                None
            } else {
                existing_sig_gen
            };
            let _ = withdraw_channel_best_effort(
                gcs,
                prefix,
                channel,
                Some(new_json_gen.as_str()),
                sig_to_withdraw,
            );
            return Err(err);
        }
    }

    if let Err(err) = gcs.put_object(&sig_obj, &sig, "text/plain; charset=utf-8", sig_gen) {
        // Delete ONLY the JSON generation we just wrote (plus the stale sig
        // generation we originally observed) so if a concurrent writer already
        // published a complete newer pair, its pair survives intact.
        let _ = withdraw_channel_best_effort(
            gcs,
            prefix,
            channel,
            Some(new_json_gen.as_str()),
            existing_sig_gen,
        );
        warn!(
            channel = channel.name(),
            error = %err,
            "signature upload failed; conditionally rolled back owned objects"
        );
        return Err(err);
    }

    info!(
        channel = channel.name(),
        build = %gh_state.build_id,
        expires_at = now_secs.saturating_add(ttl_secs),
        "published signed CDN pointer"
    );
    Ok(ReconcileOutcome::Published)
}

struct HttpGitHub {
    repo: String,
    token: String,
    rt: tokio::runtime::Runtime,
    client: reqwest::Client,
}

impl HttpGitHub {
    fn new(repo: String, token: String) -> std::result::Result<Self, PublishError> {
        rustls_provider::install_default();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| PublishError::new(format!("building GitHub HTTP runtime: {e}")))?;
        let client = rustls_provider::http_client()
            .timeout(HTTP_TIMEOUT)
            .build()
            .map_err(|e| PublishError::new(format!("building GitHub HTTP client: {e}")))?;
        Ok(Self {
            repo,
            token,
            rt,
            client,
        })
    }

    fn get_bytes(&self, url: &str, accept: &str) -> std::result::Result<Vec<u8>, PublishError> {
        let mut req = self
            .client
            .get(url)
            .header(ACCEPT, accept)
            .header(USER_AGENT, release::USER_AGENT_VALUE)
            .header(GITHUB_API_VERSION_HEADER, GITHUB_API_VERSION);
        if !self.token.is_empty() {
            req = req.header(AUTHORIZATION, format!("Bearer {}", self.token));
        }
        self.rt.block_on(async move {
            let resp = req
                .send()
                .await
                .map_err(|e| PublishError::transient(format!("GitHub GET {url} failed: {e}")))?;
            let status = resp.status();
            let bytes = resp
                .bytes()
                .await
                .map_err(|e| PublishError::transient(format!("reading GitHub GET {url}: {e}")))?;
            if status != StatusCode::OK {
                return Err(PublishError::http(
                    status.as_u16(),
                    format!("GitHub GET {url} returned HTTP {}", status.as_u16()),
                ));
            }
            Ok(bytes.to_vec())
        })
    }
}

impl GitHubApi for HttpGitHub {
    fn repo(&self) -> &str {
        &self.repo
    }

    fn get_release_by_tag(&self, tag: &str) -> std::result::Result<GitHubRelease, PublishError> {
        let encoded_tag = percent_encode_path_segment(tag);
        let url = format!(
            "https://api.github.com/repos/{}/releases/tags/{encoded_tag}",
            self.repo
        );
        let bytes = self.get_bytes(&url, "application/vnd.github+json")?;
        serde_json::from_slice(&bytes)
            .map_err(|e| PublishError::new(format!("parsing GitHub release {tag}: {e}")))
    }

    fn download_asset(&self, asset_url: &str) -> std::result::Result<Vec<u8>, PublishError> {
        let parsed = Url::parse(asset_url).map_err(|e| {
            PublishError::new(format!("invalid GitHub asset URL {asset_url:?}: {e}"))
        })?;
        if parsed.scheme() != "https" || parsed.host_str() != Some("api.github.com") {
            return Err(PublishError::new(format!(
                "refusing non-GitHub-API asset download URL {asset_url:?}"
            )));
        }
        self.get_bytes(asset_url, "application/octet-stream")
    }
}

struct HttpGcs {
    bucket: String,
    access_token: String,
    rt: tokio::runtime::Runtime,
    client: reqwest::Client,
}

#[derive(Deserialize)]
struct GcsObjectMeta {
    generation: String,
}

impl HttpGcs {
    fn new(bucket: String, access_token: String) -> std::result::Result<Self, PublishError> {
        rustls_provider::install_default();
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| PublishError::new(format!("building GCS HTTP runtime: {e}")))?;
        let client = rustls_provider::http_client()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(HTTP_TIMEOUT)
            .build()
            .map_err(|e| PublishError::new(format!("building GCS HTTP client: {e}")))?;
        Ok(Self {
            bucket,
            access_token,
            rt,
            client,
        })
    }
}

impl GcsStore for HttpGcs {
    fn get_object(
        &self,
        name: &str,
    ) -> std::result::Result<Option<(Vec<u8>, String)>, PublishError> {
        let encoded = percent_encode_path_segment(name);
        let meta_url = format!(
            "https://storage.googleapis.com/storage/v1/b/{}/o/{encoded}",
            self.bucket
        );
        let auth = format!("Bearer {}", self.access_token);
        let client = self.client.clone();
        self.rt.block_on(async move {
            let meta_resp = client
                .get(&meta_url)
                .header(AUTHORIZATION, &auth)
                .header(USER_AGENT, release::USER_AGENT_VALUE)
                .send()
                .await
                .map_err(|e| PublishError::new(format!("GCS metadata GET {name} failed: {e}")))?;
            if meta_resp.status() == StatusCode::NOT_FOUND {
                return Ok(None);
            }
            if meta_resp.status() != StatusCode::OK {
                return Err(PublishError::http(
                    meta_resp.status().as_u16(),
                    format!(
                        "GCS metadata GET {name} returned HTTP {}",
                        meta_resp.status().as_u16()
                    ),
                ));
            }
            let meta_bytes = meta_resp
                .bytes()
                .await
                .map_err(|e| PublishError::new(format!("reading GCS metadata for {name}: {e}")))?;
            let meta: GcsObjectMeta = serde_json::from_slice(&meta_bytes)
                .map_err(|e| PublishError::new(format!("parsing GCS metadata for {name}: {e}")))?;
            let media_url = format!(
                "{meta_url}?alt=media&generation={}",
                percent_encode_path_segment(&meta.generation)
            );
            let media_resp = client
                .get(&media_url)
                .header(AUTHORIZATION, &auth)
                .header(USER_AGENT, release::USER_AGENT_VALUE)
                .send()
                .await
                .map_err(|e| PublishError::new(format!("GCS media GET {name} failed: {e}")))?;
            if media_resp.status() == StatusCode::NOT_FOUND {
                return Ok(None);
            }
            if media_resp.status() != StatusCode::OK {
                return Err(PublishError::http(
                    media_resp.status().as_u16(),
                    format!(
                        "GCS media GET {name} returned HTTP {}",
                        media_resp.status().as_u16()
                    ),
                ));
            }
            let bytes = media_resp
                .bytes()
                .await
                .map_err(|e| PublishError::new(format!("reading GCS media for {name}: {e}")))?;
            Ok(Some((bytes.to_vec(), meta.generation)))
        })
    }

    fn put_object(
        &self,
        name: &str,
        data: &[u8],
        content_type: &str,
        if_generation_match: &str,
    ) -> std::result::Result<String, PublishError> {
        let boundary = "rp_cdn_pointer_boundary_7f9a3c";
        let metadata = gcs_object_metadata_json(name, content_type);
        let mut body = Vec::with_capacity(metadata.len() + data.len() + 256);
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n{metadata}\r\n--{boundary}\r\nContent-Type: {content_type}\r\n\r\n"
            )
            .as_bytes(),
        );
        body.extend_from_slice(data);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());

        let url = format!(
            "https://storage.googleapis.com/upload/storage/v1/b/{}/o?uploadType=multipart&ifGenerationMatch={}",
            self.bucket,
            percent_encode_path_segment(if_generation_match)
        );
        let auth = format!("Bearer {}", self.access_token);
        let client = self.client.clone();
        self.rt.block_on(async move {
            let resp = client
                .post(&url)
                .header(AUTHORIZATION, &auth)
                .header(USER_AGENT, release::USER_AGENT_VALUE)
                .header(
                    CONTENT_TYPE,
                    format!("multipart/related; boundary={boundary}"),
                )
                .body(body)
                .send()
                .await
                .map_err(|e| {
                    PublishError::transient(format!("GCS upload {name} transport error: {e}"))
                })?;
            let status = resp.status();
            let resp_bytes = resp.bytes().await.map_err(|e| {
                PublishError::transient(format!("reading GCS upload response {name}: {e}"))
            })?;
            if status != StatusCode::OK {
                let detail = String::from_utf8_lossy(&resp_bytes);
                return Err(PublishError::http(
                    status.as_u16(),
                    format!(
                        "GCS upload {name} failed (HTTP {}): {}",
                        status.as_u16(),
                        detail.trim()
                    ),
                ));
            }
            let meta: GcsObjectMeta = serde_json::from_slice(&resp_bytes).map_err(|e| {
                PublishError::new(format!("parsing GCS upload response for {name}: {e}"))
            })?;
            Ok(meta.generation)
        })
    }

    fn delete_object(
        &self,
        name: &str,
        if_generation_match: Option<&str>,
    ) -> std::result::Result<(), PublishError> {
        let encoded = percent_encode_path_segment(name);
        let mut url = format!(
            "https://storage.googleapis.com/storage/v1/b/{}/o/{encoded}",
            self.bucket
        );
        if let Some(generation) = if_generation_match {
            url.push_str("?ifGenerationMatch=");
            url.push_str(&percent_encode_path_segment(generation));
        }
        let auth = format!("Bearer {}", self.access_token);
        let client = self.client.clone();
        self.rt.block_on(async move {
            let resp = client
                .delete(&url)
                .header(AUTHORIZATION, &auth)
                .header(USER_AGENT, release::USER_AGENT_VALUE)
                .send()
                .await
                .map_err(|e| {
                    PublishError::new(format!("GCS DELETE {name} transport error: {e}"))
                })?;
            let status = resp.status();
            if status.is_success()
                || status == StatusCode::NOT_FOUND
                || status == StatusCode::PRECONDITION_FAILED
            {
                return Ok(());
            }
            Err(PublishError::http(
                status.as_u16(),
                format!("GCS DELETE {name} returned HTTP {}", status.as_u16()),
            ))
        })
    }
}

fn percent_encode_path_segment(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            use std::fmt::Write as _;
            let _ = write!(&mut out, "%{byte:02X}");
        }
    }
    out
}

/// CLI entrypoint for `river-pilot-installer cdn-pointer reconcile`.
/// No-op returning `Ok(())` when `RIVER_PILOT_UPDATER_CDN_BUCKET` is unset.
pub(crate) fn run_reconcile_cli(
    channels: &[Channel],
    updater_pub: &Path,
    ttl_secs: u64,
    refresh_window_secs: u64,
) -> Result<()> {
    let bucket = std::env::var("RIVER_PILOT_UPDATER_CDN_BUCKET")
        .unwrap_or_default()
        .trim()
        .to_owned();
    if bucket.is_empty() {
        info!("RIVER_PILOT_UPDATER_CDN_BUCKET is unset; skipping CDN pointer reconciliation");
        return Ok(());
    }
    let prefix = std::env::var("RIVER_PILOT_UPDATER_CDN_PREFIX")
        .ok()
        .map(|s| s.trim().trim_matches('/').to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "river-pilot".to_owned());
    let repo = std::env::var("GITHUB_REPOSITORY")
        .unwrap_or_default()
        .trim()
        .to_owned();
    ensure!(!repo.is_empty(), "GITHUB_REPOSITORY is required");
    let gh_token = std::env::var("GH_TOKEN")
        .unwrap_or_default()
        .trim()
        .to_owned();
    let gcs_token = std::env::var("GCS_ACCESS_TOKEN")
        .unwrap_or_default()
        .trim()
        .to_owned();
    ensure!(
        !gcs_token.is_empty(),
        "GCS_ACCESS_TOKEN is required when RIVER_PILOT_UPDATER_CDN_BUCKET is configured"
    );
    let signing_key = std::env::var("TAURI_SIGNING_PRIVATE_KEY").unwrap_or_default();
    let signing_password = std::env::var("TAURI_SIGNING_PRIVATE_KEY_PASSWORD").unwrap_or_default();

    let pinned_pub = load_updater_pub_b64(updater_pub)
        .with_context(|| format!("Loading updater public key from {}", updater_pub.display()))?;
    let gh = HttpGitHub::new(repo, gh_token)?;
    let gcs = HttpGcs::new(bucket, gcs_token)?;
    let signer = MinisignCliSigner::new(signing_key, signing_password, pinned_pub.clone());
    let unix_now = || {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_secs())
    };

    let mut failures = Vec::new();
    for &channel in channels {
        match reconcile_channel_with_clock(
            &gh,
            &gcs,
            &signer,
            &prefix,
            channel,
            &pinned_pub,
            &unix_now,
            ttl_secs,
            refresh_window_secs,
        ) {
            Ok(outcome) => {
                println!("[{}] {:?}", channel.name(), outcome);
            }
            Err(err) => {
                eprintln!("[{}] ERROR: {err}", channel.name());
                failures.push(format!("{}: {err}", channel.name()));
            }
        }
    }
    ensure!(
        failures.is_empty(),
        "CDN pointer reconciliation failed: {}",
        failures.join("; ")
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    const REPO: &str = "owner/river-pilot";
    const NOW: u64 = 1_800_000_000;
    const BUILD_TS: u64 = 1_799_999_000;
    const BUILD_B: &str = "261216-bbbbbbbb";
    const BUILD_A: &str = "261215-aaaaaaaa";

    // Real prehashed (`ED` / BLAKE2b-512) fixtures generated with `/usr/bin/minisign -S`.
    const TEST_PUB_B64: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXkgMzgwQkU3QTVGNzRGN0UxMwpSV1FUZmsvM3BlY0xPS0pwN3VkK0lJOHM1cncvODkwTjQ5ZTVMVEhUNStNNXBLNm1xaUsvZ2lsVgo=";
    const MANIFEST_B: &str = r#"{"build_id":"261216-bbbbbbbb","build_timestamp":1799999000}"#;
    const SUMS_B: &str =
        "6f2972b226fd86cd0d9c0af3829d95d4221b074e849c46fc646713eba52bf75e  latest.json\n";
    const SUMS_B_SIG_B64: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIG1pbmlzaWduIHNlY3JldCBrZXkKUlVRVGZrLzNwZWNMT1BOc1UrQkxNNEMxWWVZVDByemhFcm5IZmwybjBDY3Fia3krYXViWW1LOU9iSW1lNC82NzRscFJSSlhyeU9VNXNQVWxlNjFOdVVRN3RlOFlHT0wrandZPQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzk3NDg3ODQ1CWZpbGU6bXNnCWhhc2hlZApFS2craFl3MkVmNExwQlMzOE9Wd0JaWEFWQjM0TDhsWk1XVWpHcUFPT2ora2cyWURjRXFUVFlzWnovSHFpcEdJUjV4bHBra1puNTF0d1ZWYjJXZEdCUT09Cg==";
    const MANIFEST_A: &str = r#"{"build_id":"261215-aaaaaaaa","build_timestamp":1799999000}"#;
    const SUMS_A: &str =
        "dbd64ada9c2e008a2deb9f69451a07b6f2f76a1d144ad2a513dc5c1de698ef49  latest.json\n";
    const SUMS_A_SIG_B64: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIG1pbmlzaWduIHNlY3JldCBrZXkKUlVRVGZrLzNwZWNMT0lZaktSVlRiYjdhUnQ5K2FSWGxidFVXRFE4Q0FGTklPcVdQK3o5b2xzWUg1SFNzZngzSDFDWGt6dkZLc2pqNGJ0ZDQrbnhmQzd4YVZiSlJ4dWFBdndFPQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzk3NDg3ODQ1CWZpbGU6bXNnCWhhc2hlZAo0c2x5UTRWOHdzSFgyNGV0UVNGSFA3ejNkalBKRjA1Y1hITGVBNCtuck5FRi8vSTlFMEd1a3BrQkJNemltd2hvSXo5d0R6VWRtTEhFZDZmWUgwbXRCdz09Cg==";
    const PTR_B_0_SIG: &str = "untrusted comment: signature from minisign secret key\nRUQTfk/3pecLOH+O7VUy1BzO8DAXln2aVwuXlRUKEu9D7f32f0IOUmaiPUL0woQrH+fOXEa4N+ymtTKdFXOgs/lqC7bXHVTaZAE=\ntrusted comment: timestamp:1797487845\tfile:msg\thashed\nd40RQ+w3LqZ12+BV4PgYFiQhLkNjp9XdY/XHudTunJGCVyCPugUHcAmFP0V2Rr3Z2L3jPi2iQCN27G99MoOzAA==\n";
    const PTR_B_19H_SIG: &str = "untrusted comment: signature from minisign secret key\nRUQTfk/3pecLOIXu/tf3LJSJaTWtIBfGXYE4RG7RotHFBjkmyUjt8aZN8QxQ2c2TwafCl4vn5xYOkafV4E6nmSLk02qO+EhQCgU=\ntrusted comment: timestamp:1797487845\tfile:msg\thashed\n7uXDcW5Pj6NCLPRYzU3AnBFIz5ClA346nlJ1aWXtqAi5Vjg763nAKep2QtNMJNRQfGX0u9JBpezxMZQwi9QADA==\n";
    const PTR_A_19H60_SIG: &str = "untrusted comment: signature from minisign secret key\nRUQTfk/3pecLOFcRultWM2ew20wSNp74A9dvVDH/m14JILQ8291zEDA/eEcof3gGRJdI3DIQZULqM/PYyDDhwvNBN259ocuNHgc=\ntrusted comment: timestamp:1797487845\tfile:msg\thashed\nDjG5FC0lPtGnE7DSvUf6oSdzY+SEuTETnj7dEcM5KiA3RGhAa7WBBa7RUg/DVv6qLyTZPcyqmxBKDbqPJegYBQ==\n";

    struct FakeGitHub {
        releases: RefCell<HashMap<String, GitHubRelease>>,
        assets: RefCell<HashMap<String, Vec<u8>>>,
        fail_status: Cell<Option<u16>>,
        fail_build_tag_status: Cell<Option<u16>>,
    }

    impl FakeGitHub {
        fn new() -> Self {
            Self {
                releases: RefCell::new(HashMap::new()),
                assets: RefCell::new(HashMap::new()),
                fail_status: Cell::new(None),
                fail_build_tag_status: Cell::new(None),
            }
        }

        fn put_channel(&self, channel: Channel, build_id: &str) {
            let tag = channel.pointer_tag();
            let build_tag = format!("river-pilot/{build_id}");
            let body = serde_json::json!({
                "build_id": build_id,
                "build_timestamp": BUILD_TS,
                "manifest_url": format!("https://github.com/{REPO}/releases/download/{build_tag}/latest.json"),
            })
            .to_string();
            self.releases.borrow_mut().insert(
                tag.clone(),
                GitHubRelease {
                    tag_name: tag,
                    draft: false,
                    body: Some(body),
                    assets: Vec::new(),
                },
            );
        }

        fn put_build(&self, build_id: &str, files: &[(&str, &[u8])]) {
            let tag = format!("river-pilot/{build_id}");
            let mut assets = Vec::new();
            for (name, bytes) in files {
                let url =
                    format!("https://api.github.com/repos/{REPO}/releases/assets/{tag}/{name}");
                self.assets.borrow_mut().insert(url.clone(), bytes.to_vec());
                assets.push(GitHubAsset {
                    name: (*name).to_owned(),
                    url,
                });
            }
            self.releases.borrow_mut().insert(
                tag.clone(),
                GitHubRelease {
                    tag_name: tag,
                    draft: false,
                    body: None,
                    assets,
                },
            );
        }
    }

    impl GitHubApi for FakeGitHub {
        fn repo(&self) -> &str {
            REPO
        }

        fn get_release_by_tag(
            &self,
            tag: &str,
        ) -> std::result::Result<GitHubRelease, PublishError> {
            if let Some(code) = self.fail_status.get() {
                return Err(PublishError::http(code, format!("forced HTTP {code}")));
            }
            if tag != "river-pilot/latest"
                && tag != "river-pilot/main"
                && let Some(code) = self.fail_build_tag_status.get()
            {
                return Err(PublishError::http(
                    code,
                    format!("forced build HTTP {code}"),
                ));
            }
            self.releases
                .borrow()
                .get(tag)
                .cloned()
                .ok_or_else(|| PublishError::http(404, format!("missing {tag}")))
        }

        fn download_asset(&self, asset_url: &str) -> std::result::Result<Vec<u8>, PublishError> {
            self.assets
                .borrow()
                .get(asset_url)
                .cloned()
                .ok_or_else(|| PublishError::http(404, format!("missing asset {asset_url}")))
        }
    }

    type PutHook = Box<dyn FnMut(&str, &mut HashMap<String, (Vec<u8>, u64)>)>;

    struct FakeGcs {
        objects: RefCell<HashMap<String, (Vec<u8>, u64)>>,
        puts: RefCell<Vec<String>>,
        /// When `Some(n)`, the first `n` `put_object` calls succeed and every
        /// subsequent `put_object` call (including `.lock` renewals) fails with
        /// a transient transport error.
        fail_puts_after: Cell<Option<usize>>,
        on_put: RefCell<Option<PutHook>>,
    }

    impl FakeGcs {
        fn new() -> Self {
            Self {
                objects: RefCell::new(HashMap::new()),
                puts: RefCell::new(Vec::new()),
                fail_puts_after: Cell::new(None),
                on_put: RefCell::new(None),
            }
        }
    }

    impl GcsStore for FakeGcs {
        fn get_object(
            &self,
            name: &str,
        ) -> std::result::Result<Option<(Vec<u8>, String)>, PublishError> {
            Ok(self
                .objects
                .borrow()
                .get(name)
                .map(|(data, generation)| (data.clone(), generation.to_string())))
        }

        fn put_object(
            &self,
            name: &str,
            data: &[u8],
            _content_type: &str,
            if_generation_match: &str,
        ) -> std::result::Result<String, PublishError> {
            if let Some(remaining) = self.fail_puts_after.get() {
                if remaining == 0 {
                    return Err(PublishError::transient(format!(
                        "simulated GCS upload timeout for {name}"
                    )));
                }
                self.fail_puts_after.set(Some(remaining - 1));
            }
            let mut map = self.objects.borrow_mut();
            let current = map.get(name).map_or(0, |(_, g)| *g);
            if if_generation_match != current.to_string() {
                return Err(PublishError::http(412, "precondition failed"));
            }
            let next = current + 1;
            map.insert(name.to_owned(), (data.to_vec(), next));
            self.puts.borrow_mut().push(name.to_owned());
            if let Some(hook) = self.on_put.borrow_mut().as_mut() {
                hook(name, &mut map);
            }
            Ok(next.to_string())
        }

        fn delete_object(
            &self,
            name: &str,
            if_generation_match: Option<&str>,
        ) -> std::result::Result<(), PublishError> {
            let mut map = self.objects.borrow_mut();
            if let Some((_, generation)) = map.get(name)
                && let Some(expected) = if_generation_match
                && generation.to_string() != expected
            {
                return Ok(());
            }
            map.remove(name);
            Ok(())
        }
    }

    struct FixtureSigner {
        signatures: HashMap<Vec<u8>, Vec<u8>>,
        calls: Cell<usize>,
        fail: Cell<bool>,
    }

    impl FixtureSigner {
        fn new() -> Self {
            let mut signatures = HashMap::new();
            let make = |build_id: &str, now: u64| {
                let state = GitHubChannelState {
                    build_id: BuildId::parse(build_id).unwrap(),
                    build_timestamp: Some(BUILD_TS),
                    manifest_url: format!(
                        "https://github.com/{REPO}/releases/download/river-pilot/{build_id}/latest.json"
                    ),
                    build_tag: format!("river-pilot/{build_id}"),
                };
                build_pointer_payload(Channel::Release, REPO, &state, now, DEFAULT_TTL_SECS)
                    .unwrap()
            };
            signatures.insert(make(BUILD_B, NOW), PTR_B_0_SIG.as_bytes().to_vec());
            signatures.insert(
                make(BUILD_B, NOW + 19 * 3600),
                PTR_B_19H_SIG.as_bytes().to_vec(),
            );
            signatures.insert(
                make(BUILD_A, NOW + 19 * 3600 + 60),
                PTR_A_19H60_SIG.as_bytes().to_vec(),
            );
            Self {
                signatures,
                calls: Cell::new(0),
                fail: Cell::new(false),
            }
        }
    }

    impl Signer for FixtureSigner {
        fn sign(&self, payload: &[u8]) -> std::result::Result<Vec<u8>, PublishError> {
            self.calls.set(self.calls.get() + 1);
            if self.fail.get() {
                return Err(PublishError::new("simulated signing failure"));
            }
            self.signatures
                .get(payload)
                .cloned()
                .ok_or_else(|| PublishError::new("unexpected payload in fixture signer"))
        }
    }

    fn seed_valid_builds(gh: &FakeGitHub) {
        gh.put_build(
            BUILD_B,
            &[
                ("latest.json", MANIFEST_B.as_bytes()),
                ("SHA256SUMS", SUMS_B.as_bytes()),
                ("SHA256SUMS.sig", SUMS_B_SIG_B64.as_bytes()),
            ],
        );
        gh.put_build(
            BUILD_A,
            &[
                ("latest.json", MANIFEST_A.as_bytes()),
                ("SHA256SUMS", SUMS_A.as_bytes()),
                ("SHA256SUMS.sig", SUMS_A_SIG_B64.as_bytes()),
            ],
        );
    }

    #[test]
    fn publish_round_trips_into_client_parser_and_handles_noop_daily_refresh_and_rollback() {
        let gh = FakeGitHub::new();
        let gcs = FakeGcs::new();
        let signer = FixtureSigner::new();
        seed_valid_builds(&gh);
        gh.put_channel(Channel::Release, BUILD_B);

        // 1. Initial publish signs and writes both objects; client reads back the exact pointer.
        let outcome = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        assert_eq!(outcome, ReconcileOutcome::Published);
        assert_eq!(signer.calls.get(), 1);
        let (json_bytes, _) = gcs.get_object("river-pilot/release.json").unwrap().unwrap();
        let (sig_bytes, _) = gcs
            .get_object("river-pilot/release.json.minisig")
            .unwrap()
            .unwrap();
        let client_ptr = cdn_pointer::verify_and_parse_pointer(
            &json_bytes,
            std::str::from_utf8(&sig_bytes).unwrap(),
            &[TEST_PUB_B64],
            Channel::Release,
            REPO,
            NOW + 10,
        )
        .unwrap();
        assert_eq!(client_ptr.build.as_str(), BUILD_B);
        assert_eq!(
            client_ptr
                .github_channel_build
                .as_ref()
                .map(BuildId::as_str),
            Some(BUILD_B)
        );
        assert_eq!(client_ptr.build_timestamp, Some(BUILD_TS));

        // 2. 10 hours later (>= 6h left): pure no-op, ZERO signer calls and ZERO GCS writes.
        let puts_before = gcs.puts.borrow().len();
        let outcome = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW + 10 * 3600,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        assert_eq!(outcome, ReconcileOutcome::Noop);
        assert_eq!(signer.calls.get(), 1);
        assert_eq!(gcs.puts.borrow().len(), puts_before);

        // 3. 19 hours later (< 6h left): refreshes daily TTL cleanly.
        let outcome = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW + 19 * 3600,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        assert_eq!(outcome, ReconcileOutcome::Published);
        assert_eq!(signer.calls.get(), 2);

        // 4. GitHub-only rollback B -> A: reconciler detects divergence and signs A.
        gh.put_channel(Channel::Release, BUILD_A);
        let outcome = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW + 19 * 3600 + 60,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        assert_eq!(outcome, ReconcileOutcome::Published);
        let (json_a, _) = gcs.get_object("river-pilot/release.json").unwrap().unwrap();
        let (sig_a, _) = gcs
            .get_object("river-pilot/release.json.minisig")
            .unwrap()
            .unwrap();
        let rolled = cdn_pointer::verify_and_parse_pointer(
            &json_a,
            std::str::from_utf8(&sig_a).unwrap(),
            &[TEST_PUB_B64],
            Channel::Release,
            REPO,
            NOW + 19 * 3600 + 65,
        )
        .unwrap();
        assert_eq!(rolled.build.as_str(), BUILD_A);
    }

    #[test]
    fn withdraws_on_verification_signing_or_transport_doubt_and_preserves_5xx_outage() {
        let gh = FakeGitHub::new();
        let gcs = FakeGcs::new();
        let signer = FixtureSigner::new();
        seed_valid_builds(&gh);
        gh.put_channel(Channel::Release, BUILD_B);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();

        // Transient GitHub 502 preserves live valid GCS pointer.
        gh.fail_status.set(Some(502));
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 60,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_some()
        );

        // Transient GitHub 502 during daily refresh (< 6h remaining, while the
        // live pointer still matches GitHub and is unexpired) preserves the
        // working CDN pointer rather than knocking clients onto GitHub.
        gh.fail_status.set(None);
        gh.fail_build_tag_status.set(Some(502));
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 19 * 3600,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_some()
        );
        assert!(
            gcs.get_object("river-pilot/release.json.minisig")
                .unwrap()
                .is_some()
        );
        gh.fail_build_tag_status.set(None);

        // GitHub 404 withdraws stale pointer.
        gh.fail_status.set(Some(404));
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 120,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );

        // Re-seed B, then corrupt GitHub channel metadata (invalid JSON) ->
        // non-transient semantic validation failure withdraws stale B.
        gh.fail_status.set(None);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        gh.releases
            .borrow_mut()
            .get_mut("river-pilot/latest")
            .unwrap()
            .body = Some("{not valid json".to_owned());
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 60,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );
        assert!(
            gcs.get_object("river-pilot/release.json.minisig")
                .unwrap()
                .is_none()
        );
        gh.put_channel(Channel::Release, BUILD_B);

        // Re-seed B, roll back to unsigned A -> withdraws stale B.
        gh.fail_status.set(None);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        gh.put_channel(Channel::Release, BUILD_A);
        gh.put_build(
            BUILD_A,
            &[
                ("latest.json", MANIFEST_A.as_bytes()),
                ("SHA256SUMS", SUMS_A.as_bytes()),
            ],
        );
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 60,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );

        // Re-seed B, roll back to signed A, fail signing -> withdraws stale B.
        seed_valid_builds(&gh);
        gh.put_channel(Channel::Release, BUILD_B);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        gh.put_channel(Channel::Release, BUILD_A);
        signer.fail.set(true);
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 19 * 3600 + 60,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );

        // Re-seed B, roll back B -> A, fail pre-JSON `.lock` renewal with a
        // transport error (call 0 acquires `.lock`, call 1 fails renewal) ->
        // conditionally withdraws stale B even when `.lock` renewal fails.
        signer.fail.set(false);
        gh.put_channel(Channel::Release, BUILD_B);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        gh.put_channel(Channel::Release, BUILD_A);
        gcs.fail_puts_after.set(Some(1));
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 19 * 3600 + 60,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );
        assert!(
            gcs.get_object("river-pilot/release.json.minisig")
                .unwrap()
                .is_none()
        );

        // Re-seed B, roll back B -> A, allow `.lock` acquire + pre-JSON renewal
        // (calls 0 & 1), then fail BOTH `release.json` upload (call 2) AND
        // cleanup `.lock` renewal (call 3) with transport errors -> still
        // conditionally withdraws stale B.
        gcs.fail_puts_after.set(None);
        gh.put_channel(Channel::Release, BUILD_B);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        gh.put_channel(Channel::Release, BUILD_A);
        gcs.fail_puts_after.set(Some(2));
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 19 * 3600 + 60,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );
        assert!(
            gcs.get_object("river-pilot/release.json.minisig")
                .unwrap()
                .is_none()
        );

        // Transient `.lock` renewal failure during a daily refresh of an
        // unexpired matching pointer (`B == B`, 5h remaining) preserves B.
        gcs.fail_puts_after.set(None);
        gh.put_channel(Channel::Release, BUILD_B);
        reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        gcs.fail_puts_after.set(Some(1));
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW + 19 * 3600,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_some()
        );
        assert!(
            gcs.get_object("river-pilot/release.json.minisig")
                .unwrap()
                .is_some()
        );
    }

    #[test]
    fn rejects_unbound_manifest_url_repairs_malformed_sig_and_protects_412_race_winner() {
        let gh = FakeGitHub::new();
        let gcs = FakeGcs::new();
        let signer = FixtureSigner::new();
        seed_valid_builds(&gh);

        // 1. manifest_url pointing at an unverified filename under the same tag is rejected.
        gh.put_channel(Channel::Release, BUILD_B);
        gh.releases.borrow_mut().get_mut("river-pilot/latest").unwrap().body = Some(
            serde_json::json!({
                "build_id": BUILD_B,
                "build_timestamp": BUILD_TS,
                "manifest_url": format!("https://github.com/{REPO}/releases/download/river-pilot/{BUILD_B}/evil.json"),
            })
            .to_string(),
        );
        assert!(
            reconcile_channel(
                &gh,
                &gcs,
                &signer,
                "river-pilot",
                Channel::Release,
                TEST_PUB_B64,
                NOW,
                DEFAULT_TTL_SECS,
                REFRESH_WINDOW_SECS,
            )
            .is_err()
        );
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none()
        );

        // 2. Malformed stored `.minisig` ("abc" / invalid UTF-8) does not stall reconciliation.
        gh.put_channel(Channel::Release, BUILD_B);
        gcs.objects
            .borrow_mut()
            .insert("river-pilot/release.json".to_owned(), (b"{}".to_vec(), 7));
        gcs.objects.borrow_mut().insert(
            "river-pilot/release.json.minisig".to_owned(),
            (b"abc".to_vec(), 7),
        );
        let outcome = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        assert_eq!(outcome, ReconcileOutcome::Published);

        // 3. Pair-level coordination via per-channel GCS lease: while Writer A
        //    holds a fresh `.release.lock` mid-publish (having written JSON but
        //    not yet its new signature), Writer B fails cleanly with HTTP 412
        //    without reading a torn pair or clobbering/deleting Writer A's objects.
        gcs.objects.borrow_mut().clear();
        let in_flight_json = b"{\"build_id\":\"261217-cccccccc\"}\n".to_vec();
        let old_sig = b"old-sig\n".to_vec();
        gcs.objects.borrow_mut().insert(
            "river-pilot/.release.lock".to_owned(),
            (format!("{NOW}\n").into_bytes(), 1),
        );
        gcs.objects.borrow_mut().insert(
            "river-pilot/release.json".to_owned(),
            (in_flight_json.clone(), 2),
        );
        gcs.objects.borrow_mut().insert(
            "river-pilot/release.json.minisig".to_owned(),
            (old_sig.clone(), 1),
        );
        let lock_err = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW + 10,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap_err();
        assert_eq!(lock_err.status_code, Some(412));
        assert_eq!(
            gcs.get_object("river-pilot/release.json").unwrap(),
            Some((in_flight_json, "2".to_owned()))
        );
        assert_eq!(
            gcs.get_object("river-pilot/release.json.minisig").unwrap(),
            Some((old_sig, "1".to_owned()))
        );

        // Once the lease is stale (>= LOCK_TTL_SECS old after a crashed writer),
        // a successor conditionally steals the lease, repairs the pair, and
        // releases the lease cleanly.
        gcs.objects.borrow_mut().insert(
            "river-pilot/.release.lock".to_owned(),
            (format!("{}\n", NOW - LOCK_TTL_SECS - 10).into_bytes(), 1),
        );
        let recovered = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap();
        assert_eq!(recovered, ReconcileOutcome::Published);
        assert!(
            gcs.get_object("river-pilot/.release.lock")
                .unwrap()
                .is_none()
        );

        // 4. Stolen-lease fencing mid-publish: if Writer A slows down and
        //    Writer B steals `.release.lock` (gen 99) and writes a complete new
        //    pair (gen 99) between Writer A's JSON write and signature write,
        //    Writer A's pre-signature lease renewal fails with HTTP 412 and
        //    leaves Writer B's complete pair and lease untouched.
        gcs.objects.borrow_mut().clear();
        let winner_json = b"{\"build_id\":\"261217-cccccccc\"}\n".to_vec();
        let winner_sig = b"winner-sig\n".to_vec();
        let wj = winner_json.clone();
        let ws = winner_sig.clone();
        *gcs.on_put.borrow_mut() = Some(Box::new(move |name, map| {
            if name == "river-pilot/release.json" {
                map.insert(
                    "river-pilot/.release.lock".to_owned(),
                    (format!("{NOW}\n").into_bytes(), 99),
                );
                map.insert("river-pilot/release.json".to_owned(), (wj.clone(), 99));
                map.insert(
                    "river-pilot/release.json.minisig".to_owned(),
                    (ws.clone(), 99),
                );
            }
        }));
        let fenced_err = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap_err();
        assert_eq!(fenced_err.status_code, Some(412));
        assert_eq!(
            gcs.get_object("river-pilot/release.json").unwrap(),
            Some((winner_json, "99".to_owned()))
        );
        assert_eq!(
            gcs.get_object("river-pilot/release.json.minisig").unwrap(),
            Some((winner_sig, "99".to_owned()))
        );
        assert_eq!(
            gcs.get_object("river-pilot/.release.lock")
                .unwrap()
                .map(|(_, g)| g),
            Some("99".to_owned())
        );

        // 5. Lease stolen between JSON write and pre-signature renewal BEFORE
        //    Writer B writes JSON: Writer A conditionally deletes ONLY its own
        //    unpaired `new_json_gen` (leaving Writer B's lease intact) instead
        //    of leaving an unpaired JSON object behind.
        gcs.objects.borrow_mut().clear();
        *gcs.on_put.borrow_mut() = Some(Box::new(move |name, map| {
            if name == "river-pilot/release.json" {
                map.insert(
                    "river-pilot/.release.lock".to_owned(),
                    (format!("{NOW}\n").into_bytes(), 99),
                );
            }
        }));
        let stolen_before_b_wrote = reconcile_channel(
            &gh,
            &gcs,
            &signer,
            "river-pilot",
            Channel::Release,
            TEST_PUB_B64,
            NOW,
            DEFAULT_TTL_SECS,
            REFRESH_WINDOW_SECS,
        )
        .unwrap_err();
        assert_eq!(stolen_before_b_wrote.status_code, Some(412));
        assert!(
            gcs.get_object("river-pilot/release.json")
                .unwrap()
                .is_none(),
            "Writer A's unpaired JSON generation must be rolled back"
        );
        assert_eq!(
            gcs.get_object("river-pilot/.release.lock")
                .unwrap()
                .map(|(_, g)| g),
            Some("99".to_owned())
        );
    }

    #[test]
    fn minisign_cli_signer_round_trips_end_to_end_when_minisign_installed() {
        let probe = Command::new("minisign").arg("-v").output();
        if probe.is_err() {
            return;
        }
        let dir = PrivateTempDir::create("rp-minisign-e2e").unwrap();
        let sk_path = dir.path.join("test.key");
        let pk_path = dir.path.join("test.pub");
        let password = "roundtrip-test-password";
        let mut keygen = Command::new("minisign");
        keygen
            .args(["-G", "-f", "-s"])
            .arg(&sk_path)
            .arg("-p")
            .arg(&pk_path);
        process::output_with_input(
            keygen,
            format!("{password}\n{password}\n").as_bytes(),
            SIGN_TIMEOUT,
        )
        .unwrap();

        let pub_b64 = load_updater_pub_b64(&pk_path).unwrap();
        let secret_b64 = STANDARD.encode(fs_err::read(&sk_path).unwrap());
        let signer = MinisignCliSigner::new(secret_b64, password.to_owned(), pub_b64.clone());

        let state = GitHubChannelState {
            build_id: BuildId::parse(BUILD_B).unwrap(),
            build_timestamp: Some(BUILD_TS),
            manifest_url: format!(
                "https://github.com/{REPO}/releases/download/river-pilot/{BUILD_B}/latest.json"
            ),
            build_tag: format!("river-pilot/{BUILD_B}"),
        };
        let payload =
            build_pointer_payload(Channel::Release, REPO, &state, NOW, DEFAULT_TTL_SECS).unwrap();
        let sig_bytes = signer.sign(&payload).unwrap();
        let parsed = cdn_pointer::verify_and_parse_pointer(
            &payload,
            std::str::from_utf8(&sig_bytes).unwrap(),
            &[pub_b64.as_str()],
            Channel::Release,
            REPO,
            NOW + 5,
        )
        .unwrap();
        assert_eq!(parsed.build.as_str(), BUILD_B);
        assert_eq!(parsed.build_timestamp, Some(BUILD_TS));
    }
}
