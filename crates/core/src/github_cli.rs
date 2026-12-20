//! GitHub CLI health as seen by the daemon doing the PR work, not the GUI shell.
use std::{
    path::Path,
    process::Stdio,
    time::{Duration, Instant},
};

use anyhow::{Result, ensure};
use river_pilot_harness::environment::{self, Leftovers};
use serde::Serialize;
use serde_json::Value;
use tokio::sync::Mutex;

use crate::{
    app::Core,
    errors::{self, Notice},
    store::Store,
};

pub(crate) const METHOD: &str = "github_cli_status";
const NOTICE: &str = "status:github-cli";
/// Only a state, never the account, path, command output or notice text.
pub(crate) const EVENT: &str = "river-pilot-github-cli-health";

pub(crate) fn health_frame(line: &str) -> bool {
    line.strip_prefix(r#"{"event":""#)
        .and_then(|s| s.strip_prefix(EVENT))
        .is_some_and(|s| s.starts_with('"'))
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Health {
    Connected,
    NotFound,
    SignedOut,
    #[default]
    Unavailable,
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Status {
    state: Health,
    login: Option<String>,
    version: Option<String>,
    path: Option<String>,
    checked_at: String,
    last_sync_at: Option<String>,
}

// Never return command output, diagnostics, scopes or account records to a client.
fn account(bytes: &[u8]) -> (Health, Option<String>) {
    let Ok(Value::Array(accounts)) = serde_json::from_slice(bytes) else {
        return (Health::Unavailable, None);
    };
    if accounts.is_empty() {
        return (Health::SignedOut, None);
    }
    for entry in accounts {
        if entry["state"] == "success"
            && let Some(login) = entry["login"].as_str()
            && !login.is_empty()
            && login.len() <= 100
            && login
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
        {
            return (Health::Connected, Some(login.to_owned()));
        }
    }
    // A timeout or failed validation is not proof the user signed out.
    (Health::Unavailable, None)
}

async fn probe(root: &Path, program: &str) -> Result<Status> {
    let mut status = Status::default();
    let mut version = environment::grouped(program).await?;
    let executable = Path::new(version.as_std_mut().get_program());
    if executable.is_absolute()
        && executable
            .file_stem()
            .is_some_and(|s| s.eq_ignore_ascii_case("gh"))
    {
        status.path = Some(executable.to_string_lossy().into_owned());
    }
    let result = version
        .current_dir(root)
        .args(["--version"])
        .stderr(Stdio::null())
        .output(Some(Duration::from_secs(3)), Leftovers::Kill)
        .await;
    let output = match result {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound && root.is_dir() => {
            status.state = Health::NotFound;
            return Ok(status);
        }
        Ok(output) if output.status.success() => output,
        _ => return Ok(status),
    };
    status.version = std::str::from_utf8(&output.stdout)
        .ok()
        .and_then(|s| s.strip_prefix("gh version "))
        .and_then(|s| s.split_whitespace().next())
        .filter(|s| {
            s.len() <= 64
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b".-+".contains(&b))
        })
        .map(String::from);
    let output = environment::grouped(program)
        .await?
        .current_dir(root)
        .args([
            "auth",
            "status",
            "--active",
            "--hostname",
            "github.com",
            "--json",
            "hosts",
            "--jq",
            "[.hosts[\"github.com\"][]? | select(.active) | {state, login}]",
        ])
        .env("GH_PROMPT_DISABLED", "1")
        .stderr(Stdio::null())
        .output(Some(Duration::from_secs(10)), Leftovers::Kill)
        .await;
    if let Ok(output) = output {
        // An explicit empty account list can accompany a failing exit status.
        // Never claim a working login after a command failure.
        let (state, login) = account(&output.stdout);
        if output.status.success() || state == Health::SignedOut {
            (status.state, status.login) = (state, login);
        }
    }
    Ok(status)
}

/// A failed refresh updates `error` and `retryAt`, never `lastCheckedAt`.
pub(crate) fn last_sync(store: &Store) -> rusqlite::Result<Option<String>> {
    store.conn.query_row(
        "SELECT max(json_extract(p.body,'$.lastCheckedAt')) FROM prs p JOIN threads t ON t.id=p.thread_id
         WHERE json_extract(t.body,'$.deleted') IS NOT 1
           AND (json_extract(t.body,'$.host')=?1 OR EXISTS (
             SELECT 1 FROM threads v WHERE v.id=json_extract(p.body,'$.via')
               AND json_extract(v.body,'$.deleted') IS NOT 1 AND json_extract(v.body,'$.host')=?1))",
        [&store.host], |row| row.get(0),
    )
}

#[derive(Default)]
pub(crate) struct Checks {
    // Serialize probes for this computer only. No store lock spans a command.
    current: Mutex<Option<(Instant, Status)>>,
    prompted: parking_lot::Mutex<std::collections::HashMap<String, Health>>,
}

fn update_notice(core: &Core, state: Health, blocked: bool) {
    if state == Health::Unavailable {
        return;
    }
    let changed = apply_notice(core, NOTICE, "this computer", state, blocked);
    // Only blocked PR work can trigger a first prompt on another computer.
    // Resend those states in case a peer was offline the first time.
    let publish = if state == Health::Connected {
        changed
    } else {
        blocked
    };
    if publish && let Err(error) = core.emit(EVENT, state) {
        tracing::warn!(%error, "publishing GitHub CLI health");
    }
}

pub(crate) fn peer_health(core: &Core, host: &str, payload: &Value, blocked: bool) {
    let Some(peer) = core.state.peers.get(host) else {
        return;
    };
    if peer.is_shared()
        || core.state.peers.is_shared()
        || core.state.config.lock().shared_daemon.enabled
    {
        return;
    }
    let state = match payload.as_str() {
        Some("notFound") => Health::NotFound,
        Some("signedOut") => Health::SignedOut,
        Some("connected") => Health::Connected,
        _ => return,
    };
    apply_notice(
        core,
        &format!("{NOTICE}:{host}"),
        &peer.name,
        state,
        blocked,
    );
}

// Keep dismissal effective until this computer recovers or its remedy changes.
fn apply_notice(core: &Core, account: &str, computer: &str, state: Health, blocked: bool) -> bool {
    let mut prompted = core.state.github_cli.prompted.lock();
    let previous = prompted.get(account);
    if previous == Some(&state) || (!blocked && previous.is_none()) {
        return false;
    }
    let (title, text) = match state {
        Health::NotFound => (
            "Pilot can’t find GitHub CLI",
            format!(
                "To refresh pull requests, install GitHub CLI or add gh to the PATH on {computer}. Then check again in Settings → Hosts."
            ),
        ),
        Health::SignedOut => (
            "Sign in to GitHub CLI",
            format!(
                "Run gh auth login on {computer}, then check again in Settings → Hosts to restore pull request updates."
            ),
        ),
        Health::Connected => {
            if prompted.remove(account).is_none() {
                return false;
            }
            drop(prompted);
            errors::withdraw_account(core, account);
            return true;
        }
        Health::Unavailable => return false,
    };
    prompted.insert(account.into(), state);
    drop(prompted);
    errors::show(
        core,
        Notice {
            account: Some(account.to_owned()),
            open_hosts: true,
            ..Notice::new(title, &text)
        },
    );
    true
}

async fn check(core: &Core, blocked: bool) -> Result<Value> {
    let asked = Instant::now();
    let mut current = core.state.github_cli.current.lock().await;
    if current
        .as_ref()
        .is_none_or(|(at, _)| *at < asked && (!blocked || at.elapsed() >= Duration::from_secs(60)))
    {
        let mut status = if cfg!(test) || crate::agent::test_mode() {
            Status::default()
        } else {
            probe(&core.state.root, "gh").await.unwrap_or_default()
        };
        status.checked_at = crate::store::utc_now();
        *current = Some((Instant::now(), status));
    }
    let (_, status) = current.as_ref().expect("a completed probe");
    update_notice(core, status.state, blocked);
    Ok(serde_json::to_value(status)?)
}

pub(crate) async fn read(core: &Core) -> Result<Value> {
    ensure!(
        !core.state.peers.is_shared() && !core.state.config.lock().shared_daemon.enabled,
        "GitHub status is private to personal computers"
    );
    let mut status = check(core, false).await?;
    let state = core.state.clone();
    let at = tokio::task::spawn_blocking(move || last_sync(&state.reader.lock())).await??;
    status["lastSyncAt"] = at.into();
    Ok(status)
}

/// A PR failure might be a network or repository problem. Only ask the user
/// for help if a separate, bounded probe confirms an actionable CLI problem.
pub(crate) fn blocked(core: &Core) {
    if core.state.peers.is_shared() || core.state.config.lock().shared_daemon.enabled {
        return;
    }
    let weak = core.downgrade();
    core.runtime().spawn(async move {
        if let Some(core) = weak.upgrade() {
            let _ = check(&core, true).await;
        }
    });
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::{action::Actor, session, session_tests::core};
    use serde_json::json;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn only_the_health_frame_matches_the_capability_filter() -> Result<()> {
        let frame =
            |event: &str| serde_json::to_string(&json!({"event":event,"payload":"connected"}));
        assert!(health_frame(&frame(EVENT)?));
        assert!(!health_frame(&frame("river-pilot-notices")?));
        assert!(!health_frame(&frame(&format!("{EVENT}-extra"))?));
        Ok(())
    }

    #[tokio::test]
    async fn cli_checks_are_bounded_and_return_only_display_fields() -> Result<()> {
        let root = tempfile::tempdir()?;
        let file = root.path().join("gh");
        let program = file.to_str().unwrap();
        assert_eq!(probe(root.path(), program).await?.state, Health::NotFound);
        let fixture = |output: &str, code: i32| -> Result<()> {
            fs_err::write(
                &file,
                format!(
                    "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'gh version 2.88.1 (test)'; exit; fi\n[ \"$1 $2 $3 $4 $5\" = 'auth status --active --hostname github.com' ] || exit 2\necho '{output}'\nexit {code}\n"
                ),
            )?;
            fs_err::set_permissions(&file, std::fs::Permissions::from_mode(0o700))?;
            Ok(())
        };
        for code in [0, 1] {
            fixture("[]", code)?;
            assert_eq!(probe(root.path(), program).await?.state, Health::SignedOut);
        }
        for output in ["", r#"[{"state":"success","login":"stale"}]"#] {
            fixture(output, 1)?;
            assert_eq!(
                probe(root.path(), program).await?.state,
                Health::Unavailable
            );
        }
        fixture(r#"[{"state":"timeout","login":"stale"}]"#, 0)?;
        assert_eq!(
            probe(root.path(), program).await?.state,
            Health::Unavailable
        );
        fixture(
            r#"[{"state":"success","login":"octo-cat","unexpected":"not-for-display"}]"#,
            0,
        )?;
        let status = probe(root.path(), program).await?;
        assert_eq!(status.state, Health::Connected);
        assert_eq!(status.login.as_deref(), Some("octo-cat"));
        assert_eq!(status.version.as_deref(), Some("2.88.1"));
        assert_eq!(status.path.as_deref(), Some(program));
        assert!(!serde_json::to_string(&status)?.contains("not-for-display"));
        Ok(())
    }

    #[tokio::test]
    async fn prompts_once_per_problem_only_after_pr_work_and_rearms_after_recovery() -> Result<()> {
        #[derive(Default)]
        struct Signals(parking_lot::Mutex<Vec<Value>>);
        impl crate::app::Events for Signals {
            fn emit(&self, name: &str, payload: Value) -> Result<()> {
                if name == EVENT {
                    self.0.lock().push(payload);
                }
                Ok(())
            }
        }
        let root = tempfile::tempdir()?;
        let events = std::sync::Arc::new(Signals::default());
        let core = crate::session_tests::core_with(root.path(), events.clone())?;
        update_notice(&core, Health::NotFound, false);
        update_notice(&core, Health::Unavailable, true);
        assert!(core.state.notices.lock().is_empty());
        assert!(events.0.lock().is_empty());
        update_notice(&core, Health::NotFound, true);
        let first = core.state.notices.lock()[0].clone();
        assert!(first.open_hosts);
        errors::dismiss(&core, &first.id)?;
        update_notice(&core, Health::NotFound, false);
        // A computer that missed the first event can still show the remedy.
        update_notice(&core, Health::NotFound, true);
        assert!(core.state.notices.lock().is_empty());
        assert_eq!(*events.0.lock(), vec![json!("notFound"), json!("notFound")]);
        update_notice(&core, Health::SignedOut, true);
        assert_eq!(core.state.notices.lock().len(), 1);
        update_notice(&core, Health::Connected, false);
        update_notice(&core, Health::SignedOut, false);
        assert!(core.state.notices.lock().is_empty());
        update_notice(&core, Health::SignedOut, true);
        assert_eq!(core.state.notices.lock().len(), 1);

        update_notice(&core, Health::NotFound, false);
        let install = core.state.notices.lock()[0].clone();
        assert_eq!(install.title, first.title);
        update_notice(&core, Health::SignedOut, false);
        let updated = core.state.notices.lock()[0].clone();
        assert_eq!(updated.id, install.id);
        assert_ne!(updated.title, install.title);
        Ok(())
    }

    #[tokio::test]
    async fn status_is_read_only_and_does_not_fall_back_to_the_wrong_computer() -> Result<()> {
        let (_root, core) = core()?;
        assert!(crate::peers::DIAL_CAPABILITIES.contains(&METHOD));
        let status = session::backend(&core, &Actor::User, METHOD, json!({})).await?;
        assert!(status["checkedAt"].is_string());
        assert!(status["lastSyncAt"].is_null());
        assert!(
            session::backend(&core, &Actor::User, METHOD, json!({"host":"missing"}))
                .await
                .is_err()
        );
        assert!(
            session::backend(
                &core,
                &Actor::Peer("peer".into()),
                METHOD,
                json!({"host":"other"})
            )
            .await
            .is_err()
        );
        assert!(
            crate::remote_control::answer(&core, METHOD, json!({}))
                .await
                .is_ok()
        );
        assert!(
            crate::remote_control::answer(&core, METHOD, json!({"host":"other"}))
                .await
                .is_err()
        );
        core.state.peers.set_shared(true);
        assert!(
            crate::remote_control::answer(&core, METHOD, json!({}))
                .await
                .is_err()
        );
        assert!(
            session::backend(&core, &Actor::Peer("peer".into()), METHOD, json!({}))
                .await
                .is_err()
        );
        Ok(())
    }
}
