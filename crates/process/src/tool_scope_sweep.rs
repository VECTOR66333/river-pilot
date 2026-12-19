//! Shared runtime drop-in definition for sweeping leftover systemd tool scopes
//! before `river-pilot-daemon` starts.
//!
//! Both `river-pilot-harness` (which installs the drop-in during daemon
//! startup) and `river-pilot-installer` / `river-pilot-daemon` (which refresh
//! an existing runtime drop-in and reload `systemd --user` before starting or
//! restarting the unit) share this single source of truth so upgrading an
//! installation stuck on a previous hook recovers before `ExecStartPre=` runs.

/// Filename of the runtime drop-in installed under
/// `/run/user/<uid>/systemd/user/<unit>.d/`.
pub const DROPIN_NAME: &str = "50-river-pilot-tool-scopes.conf";

/// The drop-in, in the user manager's runtime directory, that makes each
/// start of a unit first stop the tool scopes bound to it, and fails the
/// start when it cannot list them or one still holds a killable or unreadable
/// cgroup after the stop. Neither the stop's status nor a scope's state is the
/// verdict: the stop fails on a scope that unloaded after the listing, and a
/// scope that outlives its stop timeout ends `failed` with processes left.
/// When a surviving scope's cgroup subtree holds only processes this user
/// manager cannot signal (such as a `root` process started via `sudo`, which
/// returns `EPERM`), or has already emptied (`populated 0`), the hook logs a
/// warning and lets the daemon start rather than wedging it in a restart loop.
pub const SWEEP: &str = r#"[Service]
ExecStartPre=/bin/sh -c 'bound=$$(systemctl --user show -p BoundBy --value %n) || exit 1; set --; for unit in $$bound; do case $$unit in river-pilot-tool-*) set -- "$$@" "$$unit";; esac; done; [ $$# -eq 0 ] && exit 0; systemctl --user stop "$$@"; cgroups=$$(systemctl --user show -p ControlGroup --value "$$@") || exit 1; check_cg() { [ -r "$$1" ] && [ -r "$$1/cgroup.procs" ] || return 1; while IFS= read -r pid || [ -n "$$pid" ]; do case $$pid in "") continue;; 0*|*[!0-9]*|???????????*) return 1;; esac; if kill -0 "$$pid" 2>/dev/null; then return 1; fi; if [ -n "$$unkillable" ]; then unkillable="$$unkillable,$$pid"; else unkillable="$$pid"; fi; done < "$$1/cgroup.procs" || return 1; for sub in "$$1"/* "$$1"/.[!.]* "$$1"/..?*; do [ -d "$$sub" ] || continue; [ -L "$$sub" ] && continue; check_cg "$$sub" || return 1; done; }; warn_cgroups=""; for cgroup in $$cgroups; do case $$cgroup in */../*|*/..) echo "river-pilot-tool scopes still hold $$cgroups after stopping $$*" >&2; exit 1;; /*) ;; *) echo "river-pilot-tool scopes still hold $$cgroups after stopping $$*" >&2; exit 1;; esac; dir="/sys/fs/cgroup$$cgroup"; unkillable=""; if ! check_cg "$$dir"; then echo "river-pilot-tool scopes still hold $$cgroups after stopping $$*" >&2; exit 1; fi; if [ -n "$$unkillable" ]; then warn_cgroups="$$warn_cgroups $$cgroup($$unkillable)"; else pop=""; if [ -r "$$dir/cgroup.events" ]; then while IFS= read -r ev || [ -n "$$ev" ]; do case $$ev in "populated 0") pop=0;; "populated 1") pop=1;; esac; done < "$$dir/cgroup.events" || pop=""; fi; if [ "$$pop" != 0 ]; then echo "river-pilot-tool scopes still hold $$cgroups after stopping $$*" >&2; exit 1; fi; fi; done; if [ -n "$$warn_cgroups" ]; then echo "river-pilot-tool scopes still hold unkillable pids after stopping $$*:$$warn_cgroups; continuing start" >&2; fi; systemctl --user reset-failed "$$@" 2>/dev/null; true'
"#;

/// Previous `SWEEP` drop-in contents superseded by [`SWEEP`].
///
/// Pre-start refresh in `river-pilot-installer` and the SSH launcher replaces
/// an existing runtime drop-in only when it matches one of these known older
/// hooks (or is a symlink), so an older installer promoted after a newer
/// daemon never downgrades the newer daemon's hook.
pub const PREVIOUS_SWEEPS: &[&str] = &[r#"[Service]
ExecStartPre=/bin/sh -c 'bound=$$(systemctl --user show -p BoundBy --value %n) || exit 1; set --; for unit in $$bound; do case $$unit in river-pilot-tool-*) set -- "$$@" "$$unit";; esac; done; [ $$# -eq 0 ] && exit 0; systemctl --user stop "$$@"; cgroups=$$(systemctl --user show -p ControlGroup --value "$$@") || exit 1; for cgroup in $$cgroups; do echo "river-pilot-tool scopes still hold $$cgroups after stopping $$*" >&2; exit 1; done; systemctl --user reset-failed "$$@" 2>/dev/null; true'
"#];

/// Whether `contents` is a known older runtime drop-in superseded by [`SWEEP`].
pub fn is_superseded_sweep(contents: &str) -> bool {
    PREVIOUS_SWEEPS.contains(&contents)
}

/// The runtime directory systemd makes for this user, `/run/user/<uid>`,
/// where its user manager listens: what a process without `XDG_RUNTIME_DIR`,
/// as one started over ssh often is, falls back to. A test beside a real
/// daemon names its own (`RIVER_PILOT_TEST_USER_RUNTIME_DIR`), so nothing it
/// starts reaches this machine's user manager or daemon.
#[cfg(unix)]
pub fn user_runtime_dir() -> std::path::PathBuf {
    std::env::var_os("RIVER_PILOT_TEST_USER_RUNTIME_DIR")
        .filter(|dir| !dir.is_empty())
        .map_or_else(
            || {
                // SAFETY: `getuid()` has no preconditions and cannot fail.
                let uid = unsafe { libc::getuid() };
                std::path::PathBuf::from(format!("/run/user/{uid}"))
            },
            std::path::PathBuf::from,
        )
}

/// Where the daemon's runtime tool-scope sweep drop-in lives for `unit`.
#[cfg(unix)]
pub fn sweep_dropin(unit: &str) -> std::path::PathBuf {
    user_runtime_dir().join(format!("systemd/user/{unit}.d/{DROPIN_NAME}"))
}
