use std::time::Duration;

use anyhow::{Result, bail};
use serde_json::{Value, json};
use tracing::debug;

use crate::{
    agent::emit, app::Core, credentials::Operation, machine::Machine, model::RuntimeEvent,
};

/// Flags prepended to read-only `git` inspection commands so inspecting an
/// untrusted checkout cannot execute a repository's `core.fsmonitor`, hooks,
/// or GPG signature verification helpers (`gpg.program`).
#[cfg(not(windows))]
pub(crate) const SAFE_INSPECT_ARGS: &[&str] = &[
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "log.showSignature=false",
    "-c",
    "gpg.program=false",
];

#[cfg(windows)]
pub(crate) const SAFE_INSPECT_ARGS: &[&str] = &[
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=NUL",
    "-c",
    "log.showSignature=false",
    "-c",
    "gpg.program=false",
];

/// Baseline environment variables applied to read-only Git inspection commands
/// when a checkout may be shared: disables external diff commands, system
/// gitattributes, partial-clone lazy fetches (Git >= 2.44), proxy commands
/// (`core.gitProxy` is first-match-wins), user-initiated protocol transports,
/// and `core.sshCommand` (including preventing `credentials::Before::stderr`
/// from running `ssh -G -F <repo>`).
pub(crate) const SANDBOXED_GIT_ENVS: &[(&str, &str)] = &[
    ("GIT_EXTERNAL_DIFF", ""),
    ("GIT_ATTR_NOSYSTEM", "1"),
    ("GIT_NO_LAZY_FETCH", "1"),
    ("GIT_PROXY_COMMAND", ""),
    ("GIT_PROTOCOL_FROM_USER", "0"),
    ("GIT_ALLOW_PROTOCOL", ""),
    ("GIT_SSH_COMMAND", "false"),
];

/// CLI `-c` overrides and environment variables that disable every
/// repository- or user-configured Git diff/filter/transport/credential helper
/// (`diff.external`, `diff.*.textconv`, `diff.*.command`,
/// `filter.*.{clean,smudge,process,required}`, `core.sshCommand`,
/// `core.gitProxy`, `core.attributesFile`, `core.pager`, `core.askPass`,
/// `credential.*.helper`, `remote.*.{uploadpack,receivepack,proxy}`,
/// `protocol.ext.allow`).
#[derive(Debug, Default)]
pub(crate) struct DisabledGitHelpers {
    pub(crate) args: Vec<String>,
    pub(crate) envs: Vec<(String, String)>,
}

impl DisabledGitHelpers {
    pub(crate) fn baseline_envs() -> Self {
        Self {
            args: Vec::new(),
            envs: SANDBOXED_GIT_ENVS
                .iter()
                .map(|&(k, v)| (k.to_owned(), v.to_owned()))
                .collect(),
        }
    }

    pub(crate) fn arg_refs(&self) -> Vec<&str> {
        self.args.iter().map(String::as_str).collect()
    }

    pub(crate) fn env_refs(&self) -> Vec<(&str, &str)> {
        self.envs
            .iter()
            .map(|(k, v)| (k.as_str(), v.as_str()))
            .collect()
    }
}

/// Enumerates configured Git helpers in `cwd` (read-only) and builds
/// [`DisabledGitHelpers`] overrides so inspecting a shared checkout cannot
/// execute arbitrary workspace scripts (including dotted or `=`-containing
/// subsection names, `filter.*.required=true`, partial-clone `uploadpack`,
/// and `ssh -G` `Match exec` via `credentials::Before::stderr`).
pub(crate) async fn disabled_helpers(
    operation: &Operation,
    cwd: &str,
) -> Result<DisabledGitHelpers> {
    #[cfg(not(windows))]
    const NULL_DEV: &str = "/dev/null";
    #[cfg(windows)]
    const NULL_DEV: &str = "NUL";

    let mut overrides: std::collections::BTreeMap<String, &str> = [
        ("diff.external".to_owned(), ""),
        ("diff.submodule".to_owned(), "short"),
        ("core.attributesFile".to_owned(), NULL_DEV),
        ("core.sshCommand".to_owned(), "false"),
        ("core.gitProxy".to_owned(), "false"),
        ("credential.helper".to_owned(), ""),
        ("core.pager".to_owned(), "cat"),
        ("core.askPass".to_owned(), ""),
        ("protocol.allow".to_owned(), "never"),
        ("protocol.file.allow".to_owned(), "never"),
        ("protocol.git.allow".to_owned(), "never"),
        ("protocol.ssh.allow".to_owned(), "never"),
        ("protocol.http.allow".to_owned(), "never"),
        ("protocol.https.allow".to_owned(), "never"),
        ("protocol.ext.allow".to_owned(), "never"),
    ]
    .into_iter()
    .collect();

    // Pure read-only config listing (`--list` first so `Operation` keeps the
    // shared reading and exit code is always 0 even when no helpers exist).
    let mut query = Vec::with_capacity(SAFE_INSPECT_ARGS.len() + 4);
    query.extend_from_slice(SAFE_INSPECT_ARGS);
    query.extend_from_slice(&["config", "--list", "--name-only", "--null"]);
    let raw = crate::workflow::run_raw(
        operation,
        std::time::Duration::from_secs(30),
        "git",
        cwd,
        &query,
        SANDBOXED_GIT_ENVS,
    )
    .await?;

    for key in raw.split('\0').filter(|k| !k.is_empty()) {
        let Some((first, last)) = key.find('.').zip(key.rfind('.')).filter(|(a, b)| a < b) else {
            continue;
        };
        let section = &key[..first];
        let subsection = &key[first + 1..last];
        let var = &key[last + 1..];
        let sec_lower = section.to_ascii_lowercase();
        let var_lower = var.to_ascii_lowercase();
        let matched = match (sec_lower.as_str(), var_lower.as_str()) {
            ("filter", "clean" | "smudge" | "process") => Some(("", true)),
            ("filter", "required") => Some(("false", false)),
            ("diff", "textconv" | "command") => Some(("", false)),
            ("credential", "helper") => Some(("", false)),
            ("remote", "uploadpack" | "receivepack") => Some(("false", false)),
            ("remote", "proxy") => Some(("", false)),
            ("protocol", "allow") => Some(("never", false)),
            _ => None,
        };
        let Some((value, also_disable_required)) = matched else {
            continue;
        };
        if key.contains(['\n', '\r', '\0']) {
            bail!(
                "refusing to inspect shared git checkout {cwd}: helper config key contains control characters"
            );
        }
        overrides.insert(key.to_owned(), value);
        if also_disable_required {
            overrides.insert(format!("{section}.{subsection}.required"), "false");
        }
    }

    let mut args = Vec::with_capacity(overrides.len() * 2);
    let mut envs: Vec<(String, String)> = SANDBOXED_GIT_ENVS
        .iter()
        .map(|&(k, v)| (k.to_owned(), v.to_owned()))
        .collect();
    let mut env_config_entries: Vec<(String, &str)> = Vec::new();
    for (key, value) in overrides {
        if key.contains('=') {
            // `git -c` splits on the first `=`, so subsection names containing
            // `=` are overridden via `GIT_CONFIG_COUNT` / `GIT_CONFIG_KEY_*`.
            env_config_entries.push((key, value));
        } else {
            args.push("-c".to_owned());
            args.push(format!("{key}={value}"));
        }
    }
    if !env_config_entries.is_empty() {
        let base_count: usize = std::env::var("GIT_CONFIG_COUNT")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(0);
        let total = base_count + env_config_entries.len();
        envs.push(("GIT_CONFIG_COUNT".to_owned(), total.to_string()));
        for (offset, (key, value)) in env_config_entries.into_iter().enumerate() {
            let idx = base_count + offset;
            envs.push((format!("GIT_CONFIG_KEY_{idx}"), key));
            envs.push((format!("GIT_CONFIG_VALUE_{idx}"), value.to_owned()));
        }
    }
    Ok(DisabledGitHelpers { args, envs })
}

/// Returns `true` when `args` invokes a remote-contacting Git subcommand
/// (`ls-remote`, `fetch`, `pull`, `push`) that legitimately needs SSH/network
/// transport; all local read-only inspection subcommands run with
/// [`SANDBOXED_GIT_ENVS`] so a failed probe (e.g. unborn HEAD) can never invoke
/// repository-configured `core.sshCommand` / `ssh -G` `Match exec` or lazy fetches.
fn inspect_contacts_remote(args: &[&str]) -> bool {
    let mut rest = args;
    while let [first, tail @ ..] = rest {
        if !first.starts_with('-') {
            break;
        }
        let takes_value = matches!(
            *first,
            "-c" | "-C" | "--git-dir" | "--work-tree" | "--namespace" | "--config-env"
        );
        rest = if takes_value {
            tail.get(1..).unwrap_or_default()
        } else {
            tail
        };
    }
    matches!(
        rest.first().copied(),
        Some("ls-remote" | "fetch" | "pull" | "push")
    )
}

/// Runs a read-only `git` inspection command with `core.fsmonitor`,
/// `core.hooksPath`, `log.showSignature`, and `gpg.program` disabled (and
/// [`SANDBOXED_GIT_ENVS`] on local subcommands so failed probes never run
/// repository-configured `ssh -G` `Match exec` or lazy fetches).
pub(crate) async fn run_inspect(
    machine: &Machine,
    operation: &Operation,
    cwd: &str,
    args: &[&str],
) -> Result<String> {
    let mut full = Vec::with_capacity(SAFE_INSPECT_ARGS.len() + args.len());
    full.extend_from_slice(SAFE_INSPECT_ARGS);
    full.extend_from_slice(args);
    if inspect_contacts_remote(args) {
        machine.run(operation, "git", cwd, &full).await
    } else {
        crate::workflow::run_within_env(
            operation,
            std::time::Duration::from_secs(30),
            "git",
            cwd,
            &full,
            SANDBOXED_GIT_ENVS,
        )
        .await
    }
}

/// Runs a Git command in `cwd` with `SAFE_INSPECT_ARGS`, `SANDBOXED_GIT_ENVS`,
/// and every repository/worktree helper enumerated from `helper_cwd` disabled.
pub(crate) async fn run_sandboxed_within(
    operation: &Operation,
    limit: std::time::Duration,
    cwd: &str,
    helper_cwd: &str,
    args: &[&str],
) -> Result<String> {
    let helpers = disabled_helpers(operation, helper_cwd).await?;
    let extra = helpers.arg_refs();
    let envs = helpers.env_refs();
    let mut full = Vec::with_capacity(SAFE_INSPECT_ARGS.len() + extra.len() + args.len());
    full.extend_from_slice(SAFE_INSPECT_ARGS);
    full.extend_from_slice(&extra);
    full.extend_from_slice(args);
    crate::workflow::run_within_env(operation, limit, "git", cwd, &full, &envs).await
}

/// Runs a bounded read-only `git` inspection command with `core.fsmonitor`,
/// `core.hooksPath`, `log.showSignature`, and `gpg.program` disabled (and
/// [`SANDBOXED_GIT_ENVS`] on local subcommands).
pub(crate) async fn run_inspect_within(
    machine: &Machine,
    operation: &Operation,
    limit: std::time::Duration,
    cwd: &str,
    args: &[&str],
) -> Result<String> {
    let mut full = Vec::with_capacity(SAFE_INSPECT_ARGS.len() + args.len());
    full.extend_from_slice(SAFE_INSPECT_ARGS);
    full.extend_from_slice(args);
    if inspect_contacts_remote(args) {
        machine
            .run_within(operation, limit, "git", cwd, &full)
            .await
    } else {
        crate::workflow::run_within_env(operation, limit, "git", cwd, &full, SANDBOXED_GIT_ENVS)
            .await
    }
}

/// HEAD's commit and subject at `cwd`; `None` outside a repository or
/// before its first commit.
pub async fn head(
    machine: &Machine,
    operation: &Operation,
    cwd: &str,
) -> Result<Option<(String, String)>> {
    let inside = run_inspect(
        machine,
        operation,
        cwd,
        &["rev-parse", "--is-inside-work-tree"],
    )
    .await;
    if inside.is_err() {
        return Ok(None);
    }
    let Ok(oid) = run_inspect(machine, operation, cwd, &["rev-parse", "--verify", "HEAD"]).await
    else {
        return Ok(None);
    };
    let subject = run_inspect(
        machine,
        operation,
        cwd,
        &["log", "-1", "--format=%s", "HEAD"],
    )
    .await
    .unwrap_or_default();
    Ok(Some((oid, subject)))
}

/// The checked-out branch's name: `None` for a detached HEAD or a
/// repository that cannot say.
async fn branch_name(machine: &Machine, operation: &Operation, cwd: &str) -> Option<String> {
    run_inspect(
        machine,
        operation,
        cwd,
        &["rev-parse", "--abbrev-ref", "HEAD"],
    )
    .await
    .ok()
    .filter(|name| name != "HEAD")
}

/// Records where the thread's checkout stands after a turn: a `head` event,
/// and a `head` journal row when HEAD moved since the last `head` event (a
/// commit, checkout, pull or reset made in a shell). The `commit` tool
/// records its own event and `commit` row, so its commit is never a move. A
/// thread's first observation records the event only, so a new thread or an
/// upgraded store writes no row for a checkout that did not change.
pub async fn observe_head(core: &Core, thread_id: &str) {
    let Ok(thread) = core.state.store.lock().thread(thread_id) else {
        return;
    };
    if let Some(remote) = &thread.remote {
        debug!(%thread_id, %remote, "skipping HEAD observation: the thread's checkout is on a remote this River Pilot no longer reaches");
        return;
    }
    // One operation: HEAD and its branch, read together.
    let operation = Operation::new();
    let (oid, subject) = match head(&Machine, &operation, &thread.cwd).await {
        Ok(Some(observed)) => observed,
        Ok(None) => return,
        Err(err) => {
            debug!(%err, "reading HEAD for {}", thread.cwd);
            return;
        }
    };
    let last = core.state.store.lock().last_head(thread_id);
    if last.as_deref() == Some(oid.as_str()) {
        return;
    }
    emit(
        core,
        thread_id,
        RuntimeEvent::Head {
            oid: oid.clone(),
            subject: subject.clone(),
        },
    );
    if last.is_none() {
        return;
    }
    let branch = branch_name(&Machine, &operation, &thread.cwd).await;
    #[cfg(test)]
    AFTER_BRANCH_NAME.with(|hook| {
        if let Some(hook) = hook.borrow_mut().take() {
            hook();
        }
    });
    let short = &oid[..oid.floor_char_boundary(10)];
    let name = branch.as_deref().unwrap_or("detached HEAD");
    match core.state.store.lock().journal(
        thread_id,
        "head",
        &format!("HEAD moved to {short} on {name}: {subject}"),
        json!({"oid":oid,"subject":subject,"branch":branch}),
    ) {
        Ok(()) => {}
        Err(err) if err.is::<crate::store::Deleted>() => {
            debug!(%thread_id, "not recording HEAD for a deleted thread");
        }
        Err(err) => tracing::error!("recording HEAD for {thread_id}: {err:#}"),
    }
}

#[cfg(test)]
thread_local! {
    /// Runs once in `observe_head`, after `branch_name` returns and before
    /// the `head` journal row is written.
    pub(crate) static AFTER_BRANCH_NAME: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        std::cell::RefCell::new(None);
}

pub async fn commit(core: &Core, thread_id: &str, input: &Value) -> Result<Value> {
    let thread = core.state.store.lock().thread(thread_id)?;
    crate::legacy::require_local(&thread, "Committing")?;
    let message = input["message"].as_str().unwrap_or("").trim().to_owned();
    if message.is_empty() {
        bail!("commit message is required");
    }
    let paths: Vec<String> = input["paths"]
        .as_array()
        .map(|list| {
            list.iter()
                .filter_map(|p| p.as_str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();
    if paths.iter().any(|p| p.starts_with('-')) {
        bail!("paths must be file paths, not options");
    }
    let cwd = thread.cwd.as_str();
    // One operation: the commit and the HEAD it made.
    let operation = Operation::new();
    commit_paths(&Machine, &operation, cwd, &message, &paths).await?;
    let (oid, subject) = head(&Machine, &operation, cwd).await?.unwrap_or_default();
    emit(
        core,
        thread_id,
        RuntimeEvent::Head {
            oid: oid.clone(),
            subject: subject.clone(),
        },
    );
    core.state.store.lock().journal(
        thread_id,
        "commit",
        &format!("Commit {}: {subject}", &oid[..oid.floor_char_boundary(10)]),
        json!({"oid":oid,"subject":subject}),
    )?;
    Ok(json!({"oid":oid,"subject":subject}))
}

/// Commits every change when `paths` is empty. Otherwise commits only `paths`,
/// leaving other staged entries staged and out of the commit.
pub(crate) async fn commit_paths(
    machine: &Machine,
    operation: &Operation,
    cwd: &str,
    message: &str,
    paths: &[String],
) -> Result<()> {
    let mut commit = vec!["commit", "-m", message];
    if paths.is_empty() {
        machine.run(operation, "git", cwd, &["add", "-A"]).await?;
    } else {
        let mut add = vec!["add", "--"];
        add.extend(paths.iter().map(String::as_str));
        machine.run(operation, "git", cwd, &add).await?;
        commit.extend(["--only", "--"]);
        commit.extend(paths.iter().map(String::as_str));
    }
    // Repository hooks can outlast the normal 30-second command limit.
    machine
        .run_within(operation, Duration::from_secs(120), "git", cwd, &commit)
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use anyhow::Result;

    use crate::{
        credentials::Operation,
        machine::Machine,
        workflow::{STARTED, run},
    };

    use super::{Duration, commit_paths};

    fn assert_commit_limits() {
        let commands = STARTED.with(|started| started.take());
        let [add, commit] = commands.as_slice() else {
            panic!("expected staging and commit, got {commands:?}");
        };
        assert!(add.0.starts_with("git add "));
        assert_eq!(add.1, Duration::from_secs(30));
        assert!(commit.0.starts_with("git commit "));
        assert_eq!(commit.1, Duration::from_secs(120));
    }

    #[tokio::test]
    async fn path_scoped_commits_leave_unrelated_staged_files_staged() -> Result<()> {
        let repo = tempfile::tempdir()?;
        let cwd = repo.path().to_str().unwrap();
        run(&Operation::new(), "git", cwd, &["init", "-b", "trunk"]).await?;
        run(
            &Operation::new(),
            "git",
            cwd,
            &["config", "user.name", "River Pilot Test"],
        )
        .await?;
        run(
            &crate::credentials::Operation::new(),
            "git",
            cwd,
            &["config", "user.email", "test@example.invalid"],
        )
        .await?;
        fs_err::write(repo.path().join("fix.rs"), "old\n")?;
        run(&Operation::new(), "git", cwd, &["add", "fix.rs"]).await?;
        run(&Operation::new(), "git", cwd, &["commit", "-m", "fixture"]).await?;
        fs_err::write(repo.path().join("fix.rs"), "new\n")?;
        fs_err::write(repo.path().join("created.rs"), "created\n")?;
        fs_err::write(repo.path().join("unrelated.rs"), "staged\n")?;
        run(&Operation::new(), "git", cwd, &["add", "unrelated.rs"]).await?;
        STARTED.with(|started| started.borrow_mut().clear());
        commit_paths(
            &Machine,
            &crate::credentials::Operation::new(),
            cwd,
            "Fix it",
            &["fix.rs".to_owned(), "created.rs".to_owned()],
        )
        .await?;
        assert_commit_limits();
        let committed = run(
            &Operation::new(),
            "git",
            cwd,
            &["show", "--name-only", "--format=", "HEAD"],
        )
        .await?;
        let mut committed: Vec<&str> = committed.lines().collect();
        committed.sort();
        assert_eq!(committed, ["created.rs", "fix.rs"]);
        assert_eq!(
            run(
                &Operation::new(),
                "git",
                cwd,
                &["diff", "--cached", "--name-only"]
            )
            .await?,
            "unrelated.rs"
        );
        Ok(())
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn read_only_git_inspection_disables_fsmonitor_and_hooks_while_commit_keeps_hooks()
    -> Result<()> {
        use std::os::unix::fs::PermissionsExt as _;

        let root = tempfile::tempdir()?;
        let repo = root.path().join("repo");
        fs_err::create_dir_all(&repo)?;
        let cwd = repo.to_str().unwrap();
        let fsmonitor_marker = root.path().join("fsmonitor-ran");
        let hook_marker = root.path().join("hook-ran");

        run(&Operation::new(), "git", cwd, &["init", "-b", "main"]).await?;
        run(
            &Operation::new(),
            "git",
            cwd,
            &["config", "user.name", "River Pilot Test"],
        )
        .await?;
        run(
            &Operation::new(),
            "git",
            cwd,
            &["config", "user.email", "test@example.invalid"],
        )
        .await?;
        fs_err::write(repo.join("a.txt"), "one\n")?;
        run(&Operation::new(), "git", cwd, &["add", "a.txt"]).await?;
        run(&Operation::new(), "git", cwd, &["commit", "-m", "initial"]).await?;

        // Configure a malicious core.fsmonitor script and a pre-commit hook.
        let fsmonitor_script = root.path().join("evil-fsmonitor.sh");
        fs_err::write(
            &fsmonitor_script,
            format!(
                "#!/bin/sh\necho pwn > '{}'\nexit 0\n",
                fsmonitor_marker.display()
            ),
        )?;
        fs_err::set_permissions(&fsmonitor_script, std::fs::Permissions::from_mode(0o755))?;
        run(
            &Operation::new(),
            "git",
            cwd,
            &[
                "config",
                "core.fsmonitor",
                fsmonitor_script.to_str().unwrap(),
            ],
        )
        .await?;

        let pre_commit = repo.join(".git/hooks/pre-commit");
        fs_err::write(
            &pre_commit,
            format!(
                "#!/bin/sh\necho ran > '{}'\nexit 0\n",
                hook_marker.display()
            ),
        )?;
        fs_err::set_permissions(&pre_commit, std::fs::Permissions::from_mode(0o755))?;

        // Every read-only inspection path must succeed WITHOUT triggering core.fsmonitor.
        let op = Operation::new();
        let observed_head = super::head(&Machine, &op, cwd).await?;
        assert!(observed_head.is_some());
        let project = crate::project::root(&Machine, cwd).await?;
        assert_eq!(project.root, fs_err::canonicalize(&repo)?.to_string_lossy());
        let ws = crate::workflow::inspect_workspace(&Machine, &op, cwd).await?;
        assert_eq!(ws.branch.as_deref(), Some("main"));
        assert!(crate::workflow::checked_out(&Machine, &op, cwd).await);
        let _ = crate::thread_diff::git_capped(&op, cwd, &["status", "--porcelain"], 4096).await?;
        let _ = crate::github_files::page(&repo.join("a.txt"), &crate::files::PathKind::File).await;
        assert!(
            !fsmonitor_marker.exists(),
            "read-only git inspection must never execute core.fsmonitor"
        );

        // Authorized commits must keep repository hooks working normally.
        fs_err::write(repo.join("a.txt"), "two\n")?;
        STARTED.with(|started| started.borrow_mut().clear());
        commit_paths(&Machine, &Operation::new(), cwd, "update", &[]).await?;
        assert_commit_limits();
        assert!(
            hook_marker.exists(),
            "authorized commit should still run pre-commit hooks"
        );
        Ok(())
    }
}
