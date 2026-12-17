//! Optional static HTTPS CDN channel pointer reader with fail-closed minisign
//! verification, bounded expiry, and GitHub-only rollback detection.
//!
//! Strictly **OFF by default**: builds with `RIVER_PILOT_UPDATER_CDN_URL` unset
//! (including forks and unconfigured dev checkouts) skip the CDN completely and
//! read GitHub Releases exactly as before.
//!
//! ## Steady-State vs. Rollback Contract
//! - Steady-state checks (`installed == pointer.build`) make **zero** GitHub
//!   requests. Because already-upgraded installs do not poll GitHub while their
//!   installed build matches the CDN pointer, the release and scheduled
//!   reconciliation workflows (PR 1c) must republish or withdraw the CDN pointer
//!   on every rollback and default `expires_at` to 24 hours.
//! - Whenever the signed CDN pointer would change the installed build (upgrade,
//!   downgrade, reinstall, or fresh install), the client verifies GitHub's live
//!   channel pointer (`river-pilot/latest` or `river-pilot/main`) against the
//!   pointer's signed `github_channel_build` field. If GitHub diverged (for
//!   example after a GitHub-only rollback), the client ignores the stale CDN
//!   pointer and follows GitHub.
//!
//! ## Minisign Key Custody & Rotation
//! - **Custody:** The release workflow reuses `TAURI_SIGNING_PRIVATE_KEY` (kept
//!   online only in the protected `release` GitHub Environment, with an offline
//!   break-glass copy of the private key + passphrase in the maintainer vault)
//!   to sign both release archives and detached `{channel}.json.minisig` files.
//! - **Verification:** Clients verify raw `{channel}.json` bytes against the
//!   pinned public keys compiled into this binary (`updater.pub`, plus
//!   [`ROTATION_PUBLIC_KEYS`] on the default flavor) **before** parsing any JSON.
//! - **Rotation (expand -> bridge -> swap -> contract):**
//!   1. Add the new public key to [`ROTATION_PUBLIC_KEYS`] and ship a dual-key
//!      bridge release signed with the old key.
//!   2. Swap `TAURI_SIGNING_PRIVATE_KEY` in the `release` environment, promote
//!      the new public key into `updater.pub`, and keep the old key in
//!      [`ROTATION_PUBLIC_KEYS`] for the rollback window.
//!   3. Remove the retired key from [`ROTATION_PUBLIC_KEYS`] once the rollback
//!      window closes.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, anyhow, bail, ensure};
use futures_util::StreamExt;
use minisign_verify::{PublicKey, Signature};
use reqwest::{StatusCode, header::USER_AGENT};
use serde::{Deserialize, Serialize};
use tracing::{debug, warn};
use url::Url;

use crate::{
    release::{self, AssetTarget, Pointer},
    state::{BuildId, Channel},
};

/// Optional build-time static HTTPS CDN base URL for signed channel pointers
/// (e.g. `https://updates.example.com/river-pilot`). Unset by default so forks and
/// unconfigured builds read GitHub Releases directly with zero external calls.
const BUILTIN_CDN_URL: Option<&str> = option_env!("RIVER_PILOT_UPDATER_CDN_URL");

/// Optional runtime override for the static CDN pointer base URL. Set to
/// `"off"`, `"none"`, `"false"`, or `"0"` to bypass the CDN and fall back
/// straight to GitHub Releases.
pub(crate) const CDN_URL_ENV: &str = "RIVER_PILOT_UPDATER_CDN_URL";

/// Additional pinned minisign public keys accepted alongside `updater.pub`
/// during planned key rotations (expand -> bridge -> swap -> contract) for the
/// default River Pilot flavor only. Entries use the same base64-encoded `.pub`
/// text format as `updater.pub`.
pub(crate) const ROTATION_PUBLIC_KEYS: &[&str] = &[];

const CDN_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const CDN_REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_CDN_POINTER_BYTES: u64 = 64 * 1024;
const MAX_CDN_SIG_BYTES: u64 = 8 * 1024;
/// Hard client-side upper bound on a signed pointer's lifetime (14 days).
/// Workflows default to a tighter 24-hour `expires_at` refreshed daily.
const MAX_POINTER_TTL_SECS: u64 = 14 * 86_400;
/// Allowed clock skew for `published_at` in the future (5 minutes).
const MAX_FUTURE_PUBLISH_SKEW_SECS: u64 = 300;
/// Schema version accepted by this client and produced by `cdn_publish`.
pub(crate) const SUPPORTED_SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CdnPointerBody {
    pub(crate) schema_version: u32,
    pub(crate) channel: String,
    pub(crate) repository: String,
    pub(crate) build_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) build_timestamp: Option<u64>,
    pub(crate) manifest_url: String,
    /// The GitHub channel pointer build (`river-pilot/latest` or
    /// `river-pilot/main`) this signed CDN pointer was published against.
    /// Must equal `build_id` (100% releases only in this PR) and is verified
    /// against live GitHub whenever `build_id` would change the installed build.
    pub(crate) github_channel_build: String,
    pub(crate) published_at: u64,
    pub(crate) expires_at: u64,
}

/// Returns the validated CDN pointer base URL when configured via runtime env
/// or build-time `option_env!`, or `None` when disabled/unset (the default).
pub(crate) fn configured_base_url() -> Option<String> {
    let runtime = std::env::var(CDN_URL_ENV).ok();
    parse_base_url(runtime.as_deref(), BUILTIN_CDN_URL, true)
        .inspect_err(|error| warn!(%error, "ignoring invalid {CDN_URL_ENV}; using GitHub Releases"))
        .ok()
        .flatten()
}

/// Parses and validates an optional CDN base URL from `(runtime, build_time)`.
/// Explicit disable sentinels (`"off"`, `"none"`, `"false"`, `"0"`) override
/// any build-time URL and return `Ok(None)`.
pub(crate) fn parse_base_url(
    runtime: Option<&str>,
    build_time: Option<&str>,
    https_only: bool,
) -> Result<Option<String>> {
    let raw = match runtime.map(str::trim) {
        Some("") | None => build_time.map(str::trim).filter(|s| !s.is_empty()),
        Some(value) => Some(value),
    };
    let Some(raw) = raw else {
        return Ok(None);
    };
    if matches!(
        raw.to_ascii_lowercase().as_str(),
        "off" | "none" | "false" | "0"
    ) {
        return Ok(None);
    }
    let parsed = Url::parse(raw).with_context(|| format!("invalid CDN pointer URL {raw:?}"))?;
    if https_only {
        ensure!(
            parsed.scheme() == "https",
            "CDN pointer URL must use https:// (got {:?})",
            parsed.scheme()
        );
    } else {
        ensure!(
            matches!(parsed.scheme(), "https" | "http"),
            "CDN pointer URL must use http(s):// (got {:?})",
            parsed.scheme()
        );
    }
    ensure!(
        parsed.host_str().is_some(),
        "CDN pointer URL must include a host"
    );
    ensure!(
        parsed.username().is_empty() && parsed.password().is_none(),
        "CDN pointer URL must not contain userinfo"
    );
    ensure!(
        parsed.query().is_none() && parsed.fragment().is_none(),
        "CDN pointer URL must not contain a query string or fragment"
    );
    Ok(Some(parsed.as_str().trim_end_matches('/').to_owned()))
}

/// Returns the pinned minisign public keys active for the current flavor.
/// `ROTATION_PUBLIC_KEYS` applies only to the default River Pilot flavor so
/// custom-flavor overrides never accept the default flavor's rotation keys.
pub(crate) fn pinned_public_keys() -> Vec<&'static str> {
    let flavor = crate::flavor::current();
    match flavor.updater_public_key {
        Some(override_key) => vec![override_key],
        None => {
            let mut keys = Vec::with_capacity(1 + ROTATION_PUBLIC_KEYS.len());
            keys.push(release::default_public_key());
            keys.extend_from_slice(ROTATION_PUBLIC_KEYS);
            keys
        }
    }
}

/// Fetches and cryptographically verifies `{base_url}/{channel}.json` +
/// `{base_url}/{channel}.json.minisig` over HTTPS (no redirects, bounded size).
pub(crate) fn fetch_pointer(base_url: &str, channel: Channel, repo: &str) -> Result<Pointer> {
    let keys = pinned_public_keys();
    fetch_pointer_with(
        base_url,
        channel,
        repo,
        &keys,
        unix_now_secs(),
        CDN_CONNECT_TIMEOUT,
        CDN_REQUEST_TIMEOUT,
    )
}

fn fetch_pointer_with(
    base_url: &str,
    channel: Channel,
    repo: &str,
    pinned_keys: &[&str],
    now_secs: u64,
    connect_timeout: Duration,
    request_timeout: Duration,
) -> Result<Pointer> {
    let json_url = format!("{base_url}/{}.json", channel.name());
    let sig_url = format!("{json_url}.minisig");
    let json_bytes = fetch_cdn_bytes(
        &json_url,
        MAX_CDN_POINTER_BYTES,
        connect_timeout,
        request_timeout,
    )?;
    let sig_bytes = fetch_cdn_bytes(
        &sig_url,
        MAX_CDN_SIG_BYTES,
        connect_timeout,
        request_timeout,
    )?;
    let sig_text =
        std::str::from_utf8(&sig_bytes).context("CDN .minisig signature is not valid UTF-8")?;
    verify_and_parse_pointer(&json_bytes, sig_text, pinned_keys, channel, repo, now_secs)
}

/// Verifies `raw_json` against `sig_text` using any pinned key in `pinned_keys`
/// BEFORE parsing JSON, then validates schema version, channel/repo binding,
/// `build_id == github_channel_build`, bounded `expires_at`, and manifest URL
/// confinement.
pub(crate) fn verify_and_parse_pointer(
    raw_json: &[u8],
    sig_text: &str,
    pinned_keys: &[&str],
    channel: Channel,
    repo: &str,
    now_secs: u64,
) -> Result<Pointer> {
    verify_detached_minisign(raw_json, sig_text, pinned_keys, true)?;

    let body: CdnPointerBody =
        serde_json::from_slice(raw_json).context("parsing signed CDN pointer JSON")?;
    ensure!(
        body.schema_version == SUPPORTED_SCHEMA_VERSION,
        "unsupported CDN pointer schema_version {} (expected {SUPPORTED_SCHEMA_VERSION})",
        body.schema_version
    );
    ensure!(
        body.channel == channel.name(),
        "CDN pointer channel {:?} does not match requested channel {:?}",
        body.channel,
        channel.name()
    );
    ensure!(
        body.repository == repo,
        "CDN pointer repository {:?} does not match expected {:?}",
        body.repository,
        repo
    );
    ensure!(
        body.published_at > 0 && body.published_at <= now_secs + MAX_FUTURE_PUBLISH_SKEW_SECS,
        "CDN pointer published_at {} is invalid for current time {now_secs}",
        body.published_at
    );
    ensure!(
        body.expires_at > body.published_at,
        "CDN pointer expires_at {} must be after published_at {}",
        body.expires_at,
        body.published_at
    );
    ensure!(
        body.expires_at - body.published_at <= MAX_POINTER_TTL_SECS,
        "CDN pointer lifetime {}s exceeds maximum {}s",
        body.expires_at - body.published_at,
        MAX_POINTER_TTL_SECS
    );
    ensure!(
        body.expires_at > now_secs,
        "CDN pointer expired at {} (now {now_secs})",
        body.expires_at
    );

    let build = BuildId::parse(&body.build_id)?;
    let github_channel_build = BuildId::parse(&body.github_channel_build)?;
    ensure!(
        build == github_channel_build,
        "CDN pointer build_id {build} must equal github_channel_build {github_channel_build}"
    );
    let manifest = match release::parse_asset_target(&body.manifest_url, repo)? {
        AssetTarget::Api(path) | AssetTarget::Direct(path) => path,
    };

    Ok(Pointer {
        build,
        build_timestamp: body.build_timestamp.filter(|&ts| ts > 0),
        manifest,
        from_cdn: true,
        github_channel_build: Some(github_channel_build),
    })
}

/// Verifies a detached minisign signature against any non-placeholder pinned
/// key in `pinned_keys`. When `allow_raw_minisig` is true (CDN `.minisig`
/// files), accepts both raw 4-line minisign text and base64-wrapped text; when
/// false (release archives), requires base64-wrapped text matching `tauri signer`.
pub(crate) fn verify_detached_minisign(
    bytes: &[u8],
    sig_text: &str,
    pinned_keys: &[&str],
    allow_raw_minisig: bool,
) -> Result<()> {
    let trimmed_sig = sig_text.trim();
    let decoded_sig = if allow_raw_minisig {
        match Signature::decode(trimmed_sig) {
            Ok(sig) => sig,
            Err(_) => {
                let decoded = release::decode_text(trimmed_sig)
                    .context("Decoding the CDN pointer signature")?;
                Signature::decode(&decoded).context("Parsing the CDN pointer signature")?
            }
        }
    } else {
        let decoded =
            release::decode_text(trimmed_sig).context("Decoding the archive signature")?;
        Signature::decode(&decoded).context("Parsing the archive signature")?
    };
    let mut usable_keys = 0usize;
    let mut last_err = None;
    for raw_key in pinned_keys {
        let trimmed_key = raw_key.trim();
        if trimmed_key.is_empty() || trimmed_key == release::PUBLIC_KEY_PLACEHOLDER {
            continue;
        }
        usable_keys += 1;
        let key_text = match release::decode_text(trimmed_key) {
            Ok(text) => text,
            Err(err) => {
                last_err = Some(err.context("Decoding pinned updater public key"));
                continue;
            }
        };
        let pubkey = match PublicKey::decode(&key_text) {
            Ok(pk) => pk,
            Err(err) => {
                last_err = Some(anyhow!("Parsing pinned updater public key: {err}"));
                continue;
            }
        };
        if pubkey.verify(bytes, &decoded_sig, true).is_ok() {
            return Ok(());
        }
        last_err = Some(anyhow!(
            "Signature did not match pinned River Pilot updater key"
        ));
    }
    ensure!(
        usable_keys > 0,
        "This build has no pinned updater public key configured"
    );
    Err(last_err.unwrap_or_else(|| anyhow!("Minisign signature verification failed")))
}

/// Cross-checks a signed CDN pointer against GitHub's channel pointer
/// (`river-pilot/{latest,main}`) whenever the CDN pointer would change the
/// installed build (upgrade, downgrade, reinstall, or fresh install).
///
/// - Steady-state hourly polls (`installed == Some(&pointer.build)`): makes
///   **zero** GitHub requests and returns `Ok(pointer)` immediately.
/// - Changing build (`installed != Some(&pointer.build)`): fetches GitHub's
///   live channel pointer and requires `github.build == pointer.build` and
///   `pointer.github_channel_build == Some(&github.build)`.
///   - Matching: GitHub agrees -> uses the CDN pointer.
///   - Diverged: a GitHub-only publish or rollback happened -> ignores the stale
///     CDN pointer and follows GitHub.
///   - Error: fails closed so a potentially withdrawn build is never installed.
pub(crate) fn verify_against_github<F>(
    pointer: Pointer,
    installed: Option<&BuildId>,
    fetch_github: F,
) -> Result<Pointer>
where
    F: FnOnce() -> Result<Pointer>,
{
    if !pointer.from_cdn || installed == Some(&pointer.build) {
        return Ok(pointer);
    }
    let github = fetch_github()?;
    if pointer.github_channel_build.as_ref() == Some(&github.build) && pointer.build == github.build
    {
        debug!(
            build = %pointer.build,
            "verified signed CDN pointer matches live GitHub channel pointer"
        );
        return Ok(pointer);
    }
    warn!(
        cdn_build = %pointer.build,
        recorded_github = ?pointer.github_channel_build.as_ref().map(BuildId::as_str),
        live_github = %github.build,
        "GitHub channel pointer diverged from signed CDN pointer; ignoring stale CDN pointer and following GitHub"
    );
    Ok(github)
}

fn fetch_cdn_bytes(
    url: &str,
    max_bytes: u64,
    connect_timeout: Duration,
    request_timeout: Duration,
) -> Result<Vec<u8>> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("creating CDN HTTP runtime")?;
    rt.block_on(async move {
        rustls_provider::install_default();
        let client = rustls_provider::http_client()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(connect_timeout)
            .timeout(request_timeout)
            .build()
            .context("building CDN HTTP client")?;
        let response = client
            .get(url)
            .header(USER_AGENT, release::USER_AGENT_VALUE)
            .send()
            .await
            .with_context(|| format!("fetching {url}"))?;
        let status = response.status();
        if status != StatusCode::OK {
            bail!("CDN GET {url} returned HTTP {}", status.as_u16());
        }
        if let Some(len) = response.content_length()
            && len > max_bytes
        {
            bail!("CDN response {url} advertised {len} bytes (max {max_bytes})");
        }
        let mut out = Vec::new();
        let mut stream = response.bytes_stream();
        while let Some(chunk) = stream.next().await {
            let chunk = chunk.with_context(|| format!("reading {url} body"))?;
            if (out.len() + chunk.len()) as u64 > max_bytes {
                bail!("CDN response {url} exceeded {max_bytes} bytes");
            }
            out.extend_from_slice(&chunk);
        }
        Ok(out)
    })
}

fn unix_now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    const REPO: &str = "riverai-org/river-pilot";
    const NOW: u64 = 1_800_000_000;

    // Real prehashed (`ED` / BLAKE2b-512) fixtures generated offline with
    // `/usr/bin/minisign -S` (matching the production `minisign` / `tauri signer`
    // wire format).
    const PRIMARY_PUB: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXkgOTYzRDQxOUEyMEVDNzhFNApSV1RrZU93Z21rRTlsa0dSdXZ1UVZUVHFwMkxWRkl3Sk4reTV1VTE4TlZaUnZXVDlGNWhyL0U4cQo=";
    const ROTATED_PUB: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXkgQzk1NTIyMTBCMjZEOTFCOApSV1M0a1cyeUVDSlZ5Y0hzdjhLbkpFQXdEZ0duemV1Z3hrSGZGK0pVcExhSm43WE9Nc3ozOU1yZgo=";
    const VALID_JSON: &str = r#"{"schema_version":1,"channel":"release","repository":"riverai-org/river-pilot","build_id":"261216-abcdef01","build_timestamp":1799999000,"manifest_url":"https://github.com/riverai-org/river-pilot/releases/download/river-pilot/261216-abcdef01/latest.json","github_channel_build":"261216-abcdef01","published_at":1799999940,"expires_at":1800086400}"#;
    const VALID_SIG_PRIMARY: &str = "untrusted comment: signature from minisign secret key\nRUTkeOwgmkE9lrNe3f4PAde8X9GlLNL62X6P6HiyhrmrV4LTWn9o0uk0DrpbtPAI/iQAgJl2CgJwboc7ZwXTG5I3EeMDS2xuhws=\ntrusted comment: timestamp:1797481683\tfile:payload.bin\thashed\nEAthUwBw3WBR6KoHnuhVHEtqikDst7/wWkAkD3bV6N3rjyViljqzY5YcIEUI3YJ2WgVn7DiyZYFEx/m0VEfTDg==\n";
    const VALID_SIG_ROTATED_B64: &str = "dW50cnVzdGVkIGNvbW1lbnQ6IHNpZ25hdHVyZSBmcm9tIG1pbmlzaWduIHNlY3JldCBrZXkKUlVTNGtXMnlFQ0pWeVlvQTNGVVZZZ1YwM3dWYk50cWNtRGFzNGlrOG9UU2tCUmdQSUk5UGFxOU5ZVDJIbERZS29rakJCZzdQM1BFRCtHSWlBR3cvRTN2eDRBYzRGOXVSYVF3PQp0cnVzdGVkIGNvbW1lbnQ6IHRpbWVzdGFtcDoxNzk3NDgxNjgzCWZpbGU6cGF5bG9hZC5iaW4JaGFzaGVkCjJmMmV1Yk9GWkEzM1R6T3FVbFNtZDYzLy9YZ2RWSTU2ZDk4SGtPVjJhZ0xETEw0YSsvM2xUWFQwR1lpN0pGTWszNFRLM1lMQi9CRzFEc1dqaCtoTUN3PT0K";
    const VALID_SIG_ATTACKER: &str = "untrusted comment: signature from minisign secret key\nRUSZ5nHLWXILJn7KTqRoJNPB4L5UfV9kDAVskQMLGUxKdrWzsYJQyGkGwyLQUE2ORlkaR/R/elx03Q14bnq0f7zsHaQsvNn34gg=\ntrusted comment: timestamp:1797481683\tfile:payload.bin\thashed\n3Ucps4Jyry8ItmIXAtsRtbSmDNnF5DEoBT46CqrwPXUxTjobqLNMjHdB5CrwTzVrhJT8MY5vDWj4HnyRN+vSBQ==\n";
    const EXPIRED_JSON: &str = r#"{"schema_version":1,"channel":"release","repository":"riverai-org/river-pilot","build_id":"261216-abcdef01","build_timestamp":1799999000,"manifest_url":"https://github.com/riverai-org/river-pilot/releases/download/river-pilot/261216-abcdef01/latest.json","github_channel_build":"261216-abcdef01","published_at":1799992800,"expires_at":1799999999}"#;
    const EXPIRED_SIG: &str = "untrusted comment: signature from minisign secret key\nRUTkeOwgmkE9lka7flurQcaASPRR0a2lLBiekQsh8ZjOZTroWL0FYBDd+2aa+GQQOgZ6b7IyhYZ1XYgdjbK4sX5wHMQQ1wm6+Qo=\ntrusted comment: timestamp:1797481683\tfile:payload.bin\thashed\ng9mZN2wvHukkxqUizPR6+l6iLXQjooadro6wqyUVpQzorclwee99ThS3NOWvZDl2d+joKQQY8bFWrPjRNoTKBA==\n";
    const TOO_LONG_JSON: &str = r#"{"schema_version":1,"channel":"release","repository":"riverai-org/river-pilot","build_id":"261216-abcdef01","build_timestamp":1799999000,"manifest_url":"https://github.com/riverai-org/river-pilot/releases/download/river-pilot/261216-abcdef01/latest.json","github_channel_build":"261216-abcdef01","published_at":1799999940,"expires_at":1801296000}"#;
    const TOO_LONG_SIG: &str = "untrusted comment: signature from minisign secret key\nRUTkeOwgmkE9lgPbo6gQQEFa5N+7YsM8lREe3hfnJDXmEoPCwBqUZUJdXFaPYkFmC8IXQEGzngEJRf2a/QFESR6wlYtuNq7wkQg=\ntrusted comment: timestamp:1797481683\tfile:payload.bin\thashed\nIXNW+ioMeR/VkAwqv07OHpGvw4jO2Q6G2AWkU2JyGQuoJydUtVXXj1YS4RVK3epz8fJI0mxTJwiZxkPD4ksiAg==\n";
    const MISMATCHED_GH_JSON: &str = r#"{"schema_version":1,"channel":"release","repository":"riverai-org/river-pilot","build_id":"261216-bbbbbbbb","build_timestamp":1799999000,"manifest_url":"https://github.com/riverai-org/river-pilot/releases/download/river-pilot/261216-bbbbbbbb/latest.json","github_channel_build":"261215-aaaaaaaa","published_at":1799999940,"expires_at":1800086400}"#;
    const MISMATCHED_GH_SIG: &str = "untrusted comment: signature from minisign secret key\nRUTkeOwgmkE9lpQKgzjq1q2/PGX0b7+AR3F46rSatGspaNCvPPgJUJYPHxq8rQ8P85mlKhjDY6MGcNrUw28nT8PyyQNr7daBdg4=\ntrusted comment: timestamp:1797481683\tfile:payload.bin\thashed\nz2NpVKNUi/ifSUi+SgxOJVzW8oFPNa6MziNGURpbmJbc4u/AcwcEoKJC9G+/dv5ZfaPQfbinukj8niOonh/nBQ==\n";
    const CORRUPT_SIG: &str = "untrusted comment: signature from minisign secret key\nRUTkeOwgmkE9loxUr87Mud/2pHybgH2HU5bP9bLzP0JR+6KokWBICM6AQG9zKxLoe6WfE46+O74IkpM5qPcC//fwiUgwHC11bgU=\ntrusted comment: timestamp:1797481683\tfile:payload.bin\thashed\nw0vZubTiVpw6f9CED1/XIrYCAPMQgvuWiTtyhs+Mc1NLhv3OEGZYmykRhDyIr6p44j52ddS2OjvuOPX4r+K+BQ==\n";

    fn spawn_http_server(
        handler: impl Fn(&str) -> (u16, Vec<u8>) + Send + Sync + 'static,
    ) -> (String, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let handler = Arc::new(handler);
        let handle = std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            rt.block_on(async move {
                let listener = tokio::net::TcpListener::from_std(listener).unwrap();
                for _ in 0..32 {
                    let Ok(Ok((mut stream, _))) =
                        tokio::time::timeout(Duration::from_secs(5), listener.accept()).await
                    else {
                        break;
                    };
                    let handler = Arc::clone(&handler);
                    tokio::spawn(async move {
                        let mut buf = [0u8; 2048];
                        let n = stream.read(&mut buf).await.unwrap_or(0);
                        let req = String::from_utf8_lossy(&buf[..n]);
                        let path = req
                            .lines()
                            .next()
                            .and_then(|line| line.split_whitespace().nth(1))
                            .unwrap_or("/");
                        let (status, body) = handler(path);
                        let reason = match status {
                            200 => "OK",
                            302 => "Found",
                            404 => "Not Found",
                            503 => "Service Unavailable",
                            _ => "Error",
                        };
                        let resp = format!(
                            "HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                        let _ = stream.write_all(&body).await;
                    });
                }
            });
        });
        (format!("http://{addr}"), handle)
    }

    #[test]
    fn base_url_parser_enforces_https_and_supports_disable_sentinels() {
        assert_eq!(parse_base_url(None, None, true).unwrap(), None);
        assert_eq!(
            parse_base_url(None, Some("https://updates.example.com/river-pilot/"), true).unwrap(),
            Some("https://updates.example.com/river-pilot".to_owned())
        );
        for sentinel in ["off", "NONE", "false", "0"] {
            assert_eq!(
                parse_base_url(
                    Some(sentinel),
                    Some("https://updates.example.com/river-pilot"),
                    true
                )
                .unwrap(),
                None
            );
        }
        assert!(
            parse_base_url(Some("http://updates.example.com/river-pilot"), None, true).is_err()
        );
        assert!(parse_base_url(Some("https://updates.example.com/rp?q=1"), None, true).is_err());
        assert!(parse_base_url(Some("https://user@updates.example.com/rp"), None, true).is_err());
    }

    #[test]
    fn verifies_real_prehashed_minisign_rotation_and_rejects_tamper_expiry_and_mismatch() {
        let pinned = [PRIMARY_PUB, ROTATED_PUB];
        let raw = VALID_JSON.as_bytes();

        let ptr =
            verify_and_parse_pointer(raw, VALID_SIG_PRIMARY, &pinned, Channel::Release, REPO, NOW)
                .unwrap();
        assert_eq!(ptr.build.as_str(), "261216-abcdef01");
        assert_eq!(
            ptr.github_channel_build.as_ref().map(BuildId::as_str),
            Some("261216-abcdef01")
        );
        assert!(ptr.from_cdn);

        // Rotated key and base64-wrapped tauri signer signature verify cleanly.
        verify_and_parse_pointer(
            raw,
            VALID_SIG_ROTATED_B64,
            &pinned,
            Channel::Release,
            REPO,
            NOW,
        )
        .unwrap();

        // Archive verification (`allow_raw_minisig = false`) accepts base64-wrapped
        // signatures and keeps rejecting raw 4-line text.
        verify_detached_minisign(raw, VALID_SIG_ROTATED_B64, &pinned, false).unwrap();
        assert!(verify_detached_minisign(raw, VALID_SIG_PRIMARY, &pinned, false).is_err());

        // Untrusted key is refused.
        assert!(
            verify_and_parse_pointer(
                raw,
                VALID_SIG_ATTACKER,
                &pinned,
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );

        // Tampered JSON bytes fail signature check BEFORE JSON parsing.
        let mut tampered = raw.to_vec();
        tampered[0] ^= 0x01;
        assert!(
            verify_and_parse_pointer(
                &tampered,
                VALID_SIG_PRIMARY,
                &pinned,
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );

        // Expired pointer, excessive TTL (> 14 days), mismatched `build_id !=
        // github_channel_build` (prevents A->B->A replay), wrong channel, wrong
        // repo, corrupt JSON, and placeholder-only key are all refused.
        assert!(
            verify_and_parse_pointer(
                EXPIRED_JSON.as_bytes(),
                EXPIRED_SIG,
                &pinned,
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );
        assert!(
            verify_and_parse_pointer(
                TOO_LONG_JSON.as_bytes(),
                TOO_LONG_SIG,
                &pinned,
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );
        assert!(
            verify_and_parse_pointer(
                MISMATCHED_GH_JSON.as_bytes(),
                MISMATCHED_GH_SIG,
                &pinned,
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );
        assert!(
            verify_and_parse_pointer(raw, VALID_SIG_PRIMARY, &pinned, Channel::Main, REPO, NOW)
                .is_err()
        );
        assert!(
            verify_and_parse_pointer(
                raw,
                VALID_SIG_PRIMARY,
                &pinned,
                Channel::Release,
                "other/repo",
                NOW
            )
            .is_err()
        );
        assert!(
            verify_and_parse_pointer(
                b"{not valid json",
                CORRUPT_SIG,
                &pinned,
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );
        assert!(
            verify_and_parse_pointer(
                raw,
                VALID_SIG_PRIMARY,
                &[release::PUBLIC_KEY_PLACEHOLDER],
                Channel::Release,
                REPO,
                NOW
            )
            .is_err()
        );
    }

    #[test]
    fn http_fetch_handles_valid_404_503_and_refuses_redirects() {
        let (base, _srv) = spawn_http_server(move |path| match path {
            "/ok/release.json" => (200, VALID_JSON.as_bytes().to_vec()),
            "/ok/release.json.minisig" => (200, VALID_SIG_PRIMARY.as_bytes().to_vec()),
            "/missing/release.json" => (404, b"not found".to_vec()),
            "/outage/release.json" => (503, b"unavailable".to_vec()),
            "/redir/release.json" => (302, b"redirect".to_vec()),
            _ => (404, Vec::new()),
        });

        let ptr = fetch_pointer_with(
            &format!("{base}/ok"),
            Channel::Release,
            REPO,
            &[PRIMARY_PUB],
            NOW,
            Duration::from_secs(2),
            Duration::from_secs(2),
        )
        .unwrap();
        assert_eq!(ptr.build.as_str(), "261216-abcdef01");

        for bad in ["missing", "outage", "redir"] {
            assert!(
                fetch_pointer_with(
                    &format!("{base}/{bad}"),
                    Channel::Release,
                    REPO,
                    &[PRIMARY_PUB],
                    NOW,
                    Duration::from_secs(2),
                    Duration::from_secs(2),
                )
                .is_err(),
                "{bad} must fail closed for GitHub fallback"
            );
        }
    }

    #[test]
    fn github_channel_build_cross_check_skips_steady_state_and_detects_rollbacks() {
        let build_a = BuildId::parse("261215-aaaaaaaa").unwrap();
        let build_b = BuildId::parse("261216-bbbbbbbb").unwrap();
        let build_a0 = BuildId::parse("261214-00000000").unwrap();
        let make_cdn = |build: &BuildId, recorded_gh: &BuildId| Pointer {
            build: build.clone(),
            build_timestamp: Some(1_800_000_000),
            manifest: "repos/riverai-org/river-pilot/releases/assets/1".to_owned(),
            from_cdn: true,
            github_channel_build: Some(recorded_gh.clone()),
        };
        let make_gh = |build: &BuildId| Pointer {
            build: build.clone(),
            build_timestamp: Some(1_799_900_000),
            manifest: "repos/riverai-org/river-pilot/releases/assets/2".to_owned(),
            from_cdn: false,
            github_channel_build: None,
        };

        // 1. Steady-state hourly check (`installed == pointer.build`): ZERO GitHub calls.
        let calls = AtomicUsize::new(0);
        let steady = verify_against_github(make_cdn(&build_b, &build_b), Some(&build_b), || {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(make_gh(&build_b))
        })
        .unwrap();
        assert_eq!(steady.build, build_b);
        assert_eq!(calls.load(Ordering::SeqCst), 0);

        // 2. Normal forward upgrade (`A -> B`, GitHub == B): uses CDN pointer.
        let calls = AtomicUsize::new(0);
        let forward = verify_against_github(make_cdn(&build_b, &build_b), Some(&build_a), || {
            calls.fetch_add(1, Ordering::SeqCst);
            Ok(make_gh(&build_b))
        })
        .unwrap();
        assert_eq!(forward.build, build_b);
        assert!(forward.from_cdn);
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        // 3. GitHub-only rollback A -> B -> A while CDN still advertises withdrawn B
        //    (installed on A, older A0, and fresh install `None`): always follows GitHub A.
        for installed in [Some(&build_a), Some(&build_a0), None] {
            let rolled_back =
                verify_against_github(make_cdn(&build_b, &build_b), installed, || {
                    Ok(make_gh(&build_a))
                })
                .unwrap();
            assert_eq!(rolled_back.build, build_a);
            assert!(!rolled_back.from_cdn);
        }

        // 4. Even a mismatched `{B, A}` pointer cannot reauthorize withdrawn B
        //    after an A -> B -> A rollback (for both existing and fresh installs).
        for installed in [Some(&build_a), None] {
            let replayed = verify_against_github(make_cdn(&build_b, &build_a), installed, || {
                Ok(make_gh(&build_a))
            })
            .unwrap();
            assert_eq!(replayed.build, build_a);
            assert!(!replayed.from_cdn);
        }

        // 5. GitHub verification failure fails closed so a withdrawn build is never installed.
        assert!(
            verify_against_github(make_cdn(&build_b, &build_b), Some(&build_a), || {
                Err(anyhow!("GitHub unavailable"))
            })
            .is_err()
        );
    }
}
