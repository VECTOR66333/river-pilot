use std::{
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, bail};
use tracing::{debug, info};

use crate::{
    process,
    state::{Paths, write_atomic},
};

#[cfg(test)]
pub const DAEMON_UNIT: &str = "river-pilot-daemon.service";

pub fn daemon_unit_name() -> &'static str {
    crate::flavor::current().systemd_daemon_unit
}

pub fn heal_service_name() -> &'static str {
    crate::flavor::current().systemd_heal_service
}

pub fn heal_timer_name() -> &'static str {
    crate::flavor::current().systemd_heal_timer
}
/// How long a restarted daemon must stay `active (running)` without a
/// restart before the installer keeps its build.
pub const STARTUP_WINDOW: Duration = Duration::from_secs(30);
/// The unit's `TimeoutStopSec`: how long systemd lets the daemon stop
/// before it sends SIGKILL.
pub const STOP_TIMEOUT: Duration = Duration::from_secs(120);
/// How long `restart_daemon` waits for `systemctl restart`: the whole stop
/// systemd allows, then the start.
pub const RESTART_TIMEOUT: Duration = Duration::from_secs(STOP_TIMEOUT.as_secs() + 30);

/// What systemd reported about the daemon across a startup window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Startup {
    Running,
    /// Why the daemon is not up, in words that follow "river-pilot-daemon <build>".
    Failed(String),
}

/// Writes the daemon unit and the hourly heal timer, refreshes any existing
/// runtime tool-scope sweep drop-in, reloads systemd when they changed, and
/// enables them. The daemon itself is (re)started by `restart_daemon` once a
/// build is in place.
pub fn ensure(paths: &Paths, installer: &Path) -> Result<()> {
    let hostname = fs_err::read_to_string("/proc/sys/kernel/hostname")?;
    let offset = heal_offset(&format!("{}\n{}", hostname.trim(), paths.home.display()));
    let mut changed = false;
    for (name, text) in units(installer, offset) {
        let path = paths.systemd_unit(name);
        if fs_err::read_to_string(&path).ok().as_deref() != Some(text.as_str()) {
            write_atomic(&path, text.as_bytes())?;
            changed = true;
        }
    }
    let daemon_unit = daemon_unit_name();
    #[cfg(unix)]
    let dropin_status = sync_sweep_dropin_file(
        &river_pilot_process::tool_scope_sweep::sweep_dropin(daemon_unit),
    )?;
    #[cfg(unix)]
    let dropin_needs_reload = dropin_status == SweepDropinStatus::Updated
        || (!changed
            && dropin_status == SweepDropinStatus::Unchanged
            && need_daemon_reload(daemon_unit, systemctl_output));
    #[cfg(not(unix))]
    let dropin_needs_reload = false;
    if changed || dropin_needs_reload {
        systemctl(&["daemon-reload"])?;
        if changed {
            info!(directory = %paths.systemd_unit("").display(), "wrote the river-pilot-daemon systemd units");
        }
        #[cfg(unix)]
        if dropin_status == SweepDropinStatus::Updated {
            info!(
                unit = daemon_unit,
                "refreshed river-pilot tool-scope sweep drop-in"
            );
        }
    }
    let heal_timer = heal_timer_name();
    systemctl(&["enable", daemon_unit])?;
    systemctl(&["enable", "--now", heal_timer])
        .with_context(|| format!("Scheduling the hourly {heal_timer}"))?;
    Ok(())
}

#[cfg(unix)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SweepDropinStatus {
    Absent,
    Unchanged,
    Updated,
}

/// Replaces an already-installed runtime tool-scope sweep drop-in only when it
/// matches a known older hook (or is a symlink). Leaves an absent drop-in
/// untouched, and never downgrades an unknown newer hook written by a newer
/// daemon before installer promotion completes.
#[cfg(unix)]
fn sync_sweep_dropin_file(dropin: &Path) -> Result<SweepDropinStatus> {
    let meta = match fs_err::symlink_metadata(dropin) {
        Ok(meta) => meta,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(SweepDropinStatus::Absent);
        }
        Err(error) => return Err(error.into()),
    };
    let sweep = river_pilot_process::tool_scope_sweep::SWEEP;
    let is_superseded = meta.file_type().is_symlink()
        || fs_err::read_to_string(dropin)
            .ok()
            .is_some_and(|text| river_pilot_process::tool_scope_sweep::is_superseded_sweep(&text));
    if is_superseded {
        write_atomic(dropin, sweep.as_bytes())?;
        return Ok(SweepDropinStatus::Updated);
    }
    Ok(SweepDropinStatus::Unchanged)
}

#[cfg(unix)]
fn need_daemon_reload(
    daemon_unit: &str,
    mut run_systemctl: impl FnMut(&[&str]) -> Result<String>,
) -> bool {
    run_systemctl(&["show", "-p", "NeedDaemonReload", "--value", daemon_unit])
        .map_or(true, |out| out.trim() != "no")
}

/// Ensures any existing runtime tool-scope sweep drop-in for `daemon_unit`
/// carries the current `SWEEP` hook and is loaded by `systemd --user` before
/// `start` or `restart` runs `ExecStartPre=`.
#[cfg(unix)]
fn refresh_sweep_dropin(daemon_unit: &str) -> Result<bool> {
    let dropin = river_pilot_process::tool_scope_sweep::sweep_dropin(daemon_unit);
    refresh_sweep_dropin_with(&dropin, daemon_unit, systemctl_output)
}

#[cfg(unix)]
fn refresh_sweep_dropin_with<F>(
    dropin: &Path,
    daemon_unit: &str,
    mut run_systemctl: F,
) -> Result<bool>
where
    F: FnMut(&[&str]) -> Result<String>,
{
    let status = sync_sweep_dropin_file(dropin)?;
    if status == SweepDropinStatus::Absent {
        return Ok(false);
    }
    let needs_reload =
        status == SweepDropinStatus::Updated || need_daemon_reload(daemon_unit, &mut run_systemctl);
    if needs_reload {
        run_systemctl(&["daemon-reload"])?;
    }
    if status == SweepDropinStatus::Updated {
        info!(
            unit = daemon_unit,
            path = %dropin.display(),
            "refreshed river-pilot tool-scope sweep drop-in before starting daemon"
        );
    }
    Ok(needs_reload)
}

/// Stops the hourly heal and removes its units; the daemon keeps running.
pub fn remove(paths: &Paths) -> Result<()> {
    let heal_timer = heal_timer_name();
    let heal_service = heal_service_name();
    if paths.systemd_unit(heal_timer).is_file() {
        systemctl(&["disable", "--now", heal_timer])?;
    }
    for name in [heal_timer, heal_service] {
        let path = paths.systemd_unit(name);
        if path.exists() {
            fs_err::remove_file(&path)?;
        }
    }
    systemctl(&["daemon-reload"])
}

/// What this user's systemd knows of the daemon's unit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DaemonUnit {
    /// Loaded, enabled or not, linked or not: systemd runs the daemon.
    Managed,
    /// Masked: nothing may start it, outside systemd either.
    Masked,
    /// No such unit, or no systemd for this user.
    Absent,
}

/// What this user's systemd knows of the daemon's unit, by its load state.
pub fn daemon_unit() -> DaemonUnit {
    #[expect(
        clippy::disallowed_methods,
        reason = "run to completion: systemctl reads the daemon's systemd user unit; it starts no process itself"
    )]
    let output = Command::new("systemctl")
        .args([
            "--user",
            "show",
            "-p",
            "LoadState",
            "--value",
            daemon_unit_name(),
        ])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output();
    match output {
        Ok(output) if output.status.success() => unit_of(&String::from_utf8_lossy(&output.stdout)),
        _ => DaemonUnit::Absent,
    }
}

fn unit_of(load_state: &str) -> DaemonUnit {
    match load_state.trim() {
        "loaded" => DaemonUnit::Managed,
        "masked" => DaemonUnit::Masked,
        _ => DaemonUnit::Absent,
    }
}

/// Starts the daemon's unit if it is not running: nothing for one that runs.
pub fn start_daemon() -> Result<()> {
    let daemon_unit = daemon_unit_name();
    #[cfg(unix)]
    refresh_sweep_dropin(daemon_unit)?;
    #[expect(
        clippy::disallowed_methods,
        reason = "run to completion: systemctl asks systemd to start the daemon's user unit; it starts no process itself"
    )]
    let mut command = Command::new("systemctl");
    command.args(["--user", "start", daemon_unit]);
    process::output(command, RESTART_TIMEOUT).context("Starting river-pilot-daemon")?;
    Ok(())
}

pub fn restart_daemon() -> Result<()> {
    let daemon_unit = daemon_unit_name();
    #[cfg(unix)]
    refresh_sweep_dropin(daemon_unit)?;
    #[expect(
        clippy::disallowed_methods,
        reason = "run to completion: systemctl asks systemd to restart the daemon's user unit; it starts no process itself"
    )]
    let mut command = Command::new("systemctl");
    command.args(["--user", "restart", daemon_unit]);
    process::output(command, RESTART_TIMEOUT).context("Restarting river-pilot-daemon")?;
    Ok(())
}

/// Polls the unit once a second for `window`. `Restart=always` turns a
/// crashing daemon into `activating (auto-restart)` with a rising
/// `NRestarts`, so any sample that is not `active (running)` at the first
/// sample's restart count fails the startup.
pub fn observe(window: Duration) -> Result<Startup> {
    let started = Instant::now();
    let baseline = show()?;
    let mut sample = baseline.clone();
    loop {
        debug!(
            ?sample,
            elapsed = started.elapsed().as_secs(),
            "river-pilot-daemon startup sample"
        );
        if sample.active != "active"
            || sample.sub != "running"
            || sample.restarts != baseline.restarts
        {
            return Ok(Startup::Failed(format!(
                "is {} ({}) with {} restarts {}s after starting",
                sample.active,
                sample.sub,
                sample.restarts,
                started.elapsed().as_secs()
            )));
        }
        if started.elapsed() >= window {
            return Ok(Startup::Running);
        }
        std::thread::sleep(Duration::from_secs(1));
        sample = show()?;
    }
}

/// Whether the unit is `active (running)` now.
pub fn running() -> Result<bool> {
    let sample = show()?;
    Ok(sample.active == "active" && sample.sub == "running")
}

/// The executable of the unit's main process, symlinks resolved; none
/// while the unit has no main process.
pub fn main_executable() -> Result<Option<PathBuf>> {
    let daemon_unit = daemon_unit_name();
    #[expect(
        clippy::disallowed_methods,
        reason = "run to completion: systemctl reads the daemon unit's main process; it starts no process itself"
    )]
    let mut command = Command::new("systemctl");
    command.args(["--user", "show", "-p", "MainPID", "--value", daemon_unit]);
    let output = process::output(command, Duration::from_secs(60))?;
    let text = String::from_utf8_lossy(&output);
    let pid: u32 = text
        .trim()
        .parse()
        .with_context(|| format!("MainPID of {daemon_unit} is not a number: {text:?}"))?;
    if pid == 0 {
        return Ok(None);
    }
    executable(pid)
        .with_context(|| format!("Reading the executable of {daemon_unit}'s main process"))
}

/// The executable of process `pid`; none once it has exited.
fn executable(pid: u32) -> Result<Option<PathBuf>> {
    match fs_err::read_link(format!("/proc/{pid}/exe")) {
        Ok(executable) => Ok(Some(executable)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Snapshot {
    active: String,
    sub: String,
    restarts: u32,
}

fn show() -> Result<Snapshot> {
    #[expect(
        clippy::disallowed_methods,
        reason = "run to completion: systemctl reads the daemon's systemd user unit; it starts no process itself"
    )]
    let mut command = Command::new("systemctl");
    command.args([
        "--user",
        "show",
        "-p",
        "ActiveState,SubState,NRestarts",
        daemon_unit_name(),
    ]);
    let output = process::output(command, Duration::from_secs(60))?;
    parse_show(&String::from_utf8_lossy(&output))
}

fn parse_show(text: &str) -> Result<Snapshot> {
    let daemon_unit = daemon_unit_name();
    let mut active = None;
    let mut sub = None;
    let mut restarts = None;
    for line in text.lines() {
        match line.split_once('=') {
            Some(("ActiveState", value)) => active = Some(value.trim().to_owned()),
            Some(("SubState", value)) => sub = Some(value.trim().to_owned()),
            Some(("NRestarts", value)) => {
                restarts = Some(value.trim().parse().with_context(|| {
                    format!("NRestarts of {daemon_unit} is not a number: {value:?}")
                })?);
            }
            _ => {}
        }
    }
    match (active, sub, restarts) {
        (Some(active), Some(sub), Some(restarts)) => Ok(Snapshot {
            active,
            sub,
            restarts,
        }),
        _ => bail!(
            "systemctl show {daemon_unit} did not report ActiveState, SubState, and NRestarts: {text:?}"
        ),
    }
}

// FNV-1a, not std's hasher: a host's offset must not move between builds.
fn heal_offset(host: &str) -> u32 {
    let hash = host.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3)
    });
    (hash % 3600) as u32
}

pub fn units(installer: &Path, offset: u32) -> [(&'static str, String); 3] {
    let flavor = crate::flavor::current();
    let installer = installer.to_string_lossy();
    let product = flavor.product_name;
    let slug = flavor.slug;
    let daemon_name = flavor.daemon_name;
    [
        (
            flavor.systemd_daemon_unit,
            format!(
                "\
[Unit]
Description={product} daemon
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=%h/.local/share/{slug}/daemon/current/{daemon_name} run
Restart=always
RestartSec=2
OOMPolicy=continue
TimeoutStopSec={}

[Install]
WantedBy=default.target
",
                STOP_TIMEOUT.as_secs()
            ),
        ),
        (
            flavor.systemd_heal_service,
            format!(
                "\
[Unit]
Description=Update or repair {daemon_name}

[Service]
Type=oneshot
ExecStart={installer} heal --daemon
"
            ),
        ),
        (
            flavor.systemd_heal_timer,
            format!(
                "\
[Unit]
Description=Hourly {daemon_name} update

[Timer]
OnCalendar=*-*-* *:{:02}:{:02}
Persistent=true

[Install]
WantedBy=timers.target
",
                offset / 60,
                offset % 60
            ),
        ),
    ]
}

fn systemctl_output(args: &[&str]) -> Result<String> {
    #[expect(
        clippy::disallowed_methods,
        reason = "run to completion: systemctl manages the daemon's systemd user unit; it starts no process itself"
    )]
    let mut command = Command::new("systemctl");
    command.arg("--user").args(args);
    let output = process::output(command, Duration::from_secs(60))?;
    Ok(String::from_utf8_lossy(&output).into_owned())
}

fn systemctl(args: &[&str]) -> Result<()> {
    systemctl_output(args)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::*;

    #[test]
    fn a_unit_is_the_daemons_by_its_load_state() {
        assert_eq!(unit_of("loaded\n"), DaemonUnit::Managed);
        assert_eq!(unit_of("masked\n"), DaemonUnit::Masked);
        assert_eq!(unit_of("not-found\n"), DaemonUnit::Absent);
        assert_eq!(unit_of(""), DaemonUnit::Absent);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_process_that_exited_has_no_executable() {
        let mut child = Command::new("true").spawn().unwrap();
        child.wait().unwrap();
        assert_eq!(executable(child.id()).unwrap(), None);
        assert!(executable(std::process::id()).unwrap().is_some());
    }

    #[test]
    fn the_units_render_exactly() {
        let [daemon, service, timer] =
            units(Path::new("/usr/local/bin/river-pilot-installer"), 754);
        assert_eq!(daemon.0, "river-pilot-daemon.service");
        assert_eq!(
            daemon.1,
            "[Unit]\n\
             Description=River Pilot daemon\n\
             After=network-online.target\n\
             Wants=network-online.target\n\
             \n\
             [Service]\n\
             ExecStart=%h/.local/share/river-pilot/daemon/current/river-pilot-daemon run\n\
             Restart=always\n\
             RestartSec=2\n\
             OOMPolicy=continue\n\
             TimeoutStopSec=120\n\
             \n\
             [Install]\n\
             WantedBy=default.target\n"
        );
        assert_eq!(service.0, "river-pilot-installer-heal.service");
        assert_eq!(
            service.1,
            "[Unit]\n\
             Description=Update or repair river-pilot-daemon\n\
             \n\
             [Service]\n\
             Type=oneshot\n\
             ExecStart=/usr/local/bin/river-pilot-installer heal --daemon\n"
        );
        assert_eq!(timer.0, "river-pilot-installer-heal.timer");
        assert_eq!(
            timer.1,
            "[Unit]\n\
             Description=Hourly river-pilot-daemon update\n\
             \n\
             [Timer]\n\
             OnCalendar=*-*-* *:12:34\n\
             Persistent=true\n\
             \n\
             [Install]\n\
             WantedBy=timers.target\n"
        );
    }

    #[test]
    fn each_host_heals_at_its_own_fixed_second_of_the_hour() {
        let host = "vm-ada\n/home/ada";
        assert_eq!(heal_offset(host), heal_offset(host));
        assert_ne!(
            heal_offset("vm-cleo\n/home/cleo"),
            heal_offset("vm-finn\n/home/finn")
        );
        let offsets: Vec<u32> = (0..200)
            .map(|n| heal_offset(&format!("vm-{n}\n/home/user{n}")))
            .collect();
        assert!(offsets.iter().all(|offset| *offset < 3600), "{offsets:?}");
        let minutes: BTreeSet<u32> = offsets.iter().map(|offset| offset / 60).collect();
        assert!(
            minutes.len() >= 50,
            "200 hosts heal in only {} distinct minutes: {minutes:?}",
            minutes.len()
        );
    }

    #[test]
    fn systemctl_show_output_is_parsed() {
        assert_eq!(
            parse_show("ActiveState=active\nSubState=running\nNRestarts=0\n").unwrap(),
            Snapshot {
                active: "active".to_owned(),
                sub: "running".to_owned(),
                restarts: 0,
            }
        );
        assert_eq!(
            parse_show("NRestarts=3\nActiveState=activating\nSubState=auto-restart\n").unwrap(),
            Snapshot {
                active: "activating".to_owned(),
                sub: "auto-restart".to_owned(),
                restarts: 3,
            }
        );
        assert!(parse_show("ActiveState=active\nSubState=running\n").is_err());
        assert!(parse_show("ActiveState=active\nSubState=running\nNRestarts=many\n").is_err());
    }

    #[test]
    fn units_land_under_the_user_systemd_directory() {
        let paths = Paths::new("/home/ada".into());
        assert_eq!(
            paths.systemd_unit(DAEMON_UNIT),
            Path::new("/home/ada/.config/systemd/user/river-pilot-daemon.service")
        );
    }

    #[cfg(unix)]
    fn unkillable_pid() -> u32 {
        use rustix::process::{Pid, test_kill_process};
        if test_kill_process(Pid::INIT) == Err(rustix::io::Errno::PERM) {
            return 1;
        }
        #[cfg(target_os = "linux")]
        if let Ok(entries) = fs_err::read_dir("/proc") {
            for entry in entries.flatten() {
                let Some(raw) = entry
                    .file_name()
                    .to_str()
                    .and_then(|name| name.parse::<i32>().ok())
                    .filter(|&pid| pid > 0)
                    .and_then(Pid::from_raw)
                else {
                    continue;
                };
                if test_kill_process(raw) == Err(rustix::io::Errno::PERM) {
                    return raw.as_raw_nonzero().get() as u32;
                }
            }
        }
        let mut child = Command::new("/bin/sh")
            .args(["-c", "exit 0"])
            .spawn()
            .unwrap();
        let exited = child.id();
        child.wait().unwrap();
        exited
    }

    #[cfg(unix)]
    fn run_loaded_sweep(dropin_text: &str, cgroup_root: &Path, survivor_scope: &str) -> bool {
        use std::os::unix::fs::PermissionsExt;

        let line = dropin_text
            .lines()
            .find_map(|line| line.strip_prefix("ExecStartPre=/bin/sh -c '"))
            .and_then(|line| line.strip_suffix('\''))
            .expect("drop-in must contain one /bin/sh -c ExecStartPre");
        let script = line
            .replace("$$", "$")
            .replace("%n", DAEMON_UNIT)
            .replace("/sys/fs/cgroup", &cgroup_root.display().to_string());
        let bin = tempfile::tempdir().unwrap();
        let systemctl_bin = bin.path().join("systemctl");
        fs_err::write(
            &systemctl_bin,
            format!(
                r#"#!/bin/sh
case "$*" in
*"-p BoundBy"*) echo '{survivor_scope}';;
*"-p ControlGroup"*) echo '/river-pilot-tools.slice/{survivor_scope}'; echo;;
*" stop "*) exit 0;;
esac
"#
            ),
        )
        .unwrap();
        fs_err::set_permissions(&systemctl_bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = format!(
            "{}:{}",
            bin.path().display(),
            std::env::var("PATH").unwrap_or_default()
        );
        Command::new("/bin/sh")
            .args(["-c", &script])
            .env("PATH", path)
            .status()
            .unwrap()
            .success()
    }

    #[cfg(unix)]
    #[test]
    fn refresh_sweep_dropin_replaces_previous_hook_and_unblocks_restart_with_eperm_survivor() {
        let previous_sweep = river_pilot_process::tool_scope_sweep::PREVIOUS_SWEEPS[0];
        let survivor_scope = "river-pilot-tool-survivor.scope";
        let unkillable = unkillable_pid();

        // Surviving scope cgroup holding an unkillable (EPERM) process.
        let cgroup_root = tempfile::tempdir().unwrap();
        let cg_dir = cgroup_root
            .path()
            .join("river-pilot-tools.slice")
            .join(survivor_scope);
        fs_err::create_dir_all(&cg_dir).unwrap();
        fs_err::write(cg_dir.join("cgroup.procs"), format!("{unkillable}\n")).unwrap();
        fs_err::write(cg_dir.join("cgroup.events"), "populated 1\nfrozen 0\n").unwrap();

        // Runtime drop-in left behind by an installation running the previous build.
        let runtime = tempfile::tempdir().unwrap();
        let dropin = runtime.path().join(format!(
            "systemd/user/{DAEMON_UNIT}.d/{}",
            river_pilot_process::tool_scope_sweep::DROPIN_NAME
        ));
        fs_err::create_dir_all(dropin.parent().unwrap()).unwrap();
        fs_err::write(&dropin, previous_sweep).unwrap();

        // Simulated systemd manager state: only updates `loaded` on `daemon-reload`.
        let mut loaded = previous_sweep.to_owned();
        let mut calls: Vec<String> = Vec::new();

        // Baseline: with the previous hook still loaded, starting fails against the survivor.
        assert!(
            !run_loaded_sweep(&loaded, cgroup_root.path(), survivor_scope),
            "previous hook must reproduce the restart wedge against an unkillable survivor"
        );

        // Installer refreshes the drop-in and reloads systemd BEFORE restarting the unit.
        let refreshed = refresh_sweep_dropin_with(&dropin, DAEMON_UNIT, |args| {
            calls.push(args.join(" "));
            if args == ["daemon-reload"] {
                loaded = fs_err::read_to_string(&dropin)?;
                return Ok(String::new());
            }
            if args.starts_with(&["show", "-p", "NeedDaemonReload"]) {
                let on_disk = fs_err::read_to_string(&dropin)?;
                return Ok(if on_disk == loaded { "no\n" } else { "yes\n" }.to_owned());
            }
            Ok(String::new())
        })
        .unwrap();
        assert!(refreshed);
        assert_eq!(
            fs_err::read_to_string(&dropin).unwrap(),
            river_pilot_process::tool_scope_sweep::SWEEP
        );
        assert_eq!(calls, vec!["daemon-reload"]);

        // Now starting executes the reloaded replacement hook and succeeds.
        assert!(
            run_loaded_sweep(&loaded, cgroup_root.path(), survivor_scope),
            "reloaded replacement hook must unblock daemon startup with an unkillable survivor"
        );

        // Second call with current hook already loaded does not reload again.
        calls.clear();
        let refreshed = refresh_sweep_dropin_with(&dropin, DAEMON_UNIT, |args| {
            calls.push(args.join(" "));
            if args.starts_with(&["show", "-p", "NeedDaemonReload"]) {
                return Ok("no\n".to_owned());
            }
            Ok(String::new())
        })
        .unwrap();
        assert!(!refreshed);
        assert_eq!(
            calls,
            vec![format!("show -p NeedDaemonReload --value {DAEMON_UNIT}")]
        );

        // If a prior run updated the file on disk but exited before daemon-reload,
        // NeedDaemonReload=yes still triggers daemon-reload before start.
        calls.clear();
        let refreshed = refresh_sweep_dropin_with(&dropin, DAEMON_UNIT, |args| {
            calls.push(args.join(" "));
            if args.starts_with(&["show", "-p", "NeedDaemonReload"]) {
                return Ok("yes\n".to_owned());
            }
            Ok(String::new())
        })
        .unwrap();
        assert!(refreshed);
        assert_eq!(
            calls,
            vec![
                format!("show -p NeedDaemonReload --value {DAEMON_UNIT}"),
                "daemon-reload".to_owned(),
            ]
        );

        // A symlinked drop-in is replaced atomically with a regular file and reloaded.
        let target = runtime.path().join("other.conf");
        fs_err::write(&target, river_pilot_process::tool_scope_sweep::SWEEP).unwrap();
        fs_err::remove_file(&dropin).unwrap();
        std::os::unix::fs::symlink(&target, &dropin).unwrap();
        calls.clear();
        let refreshed = refresh_sweep_dropin_with(&dropin, DAEMON_UNIT, |args| {
            calls.push(args.join(" "));
            Ok(String::new())
        })
        .unwrap();
        assert!(refreshed);
        assert!(
            !fs_err::symlink_metadata(&dropin)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(calls, vec!["daemon-reload"]);

        // An unknown newer hook written by a newer daemon is never downgraded.
        let future_hook = "[Service]\nExecStartPre=/bin/sh -c 'future-hook'\n";
        fs_err::write(&dropin, future_hook).unwrap();
        calls.clear();
        let refreshed = refresh_sweep_dropin_with(&dropin, DAEMON_UNIT, |args| {
            calls.push(args.join(" "));
            if args.starts_with(&["show", "-p", "NeedDaemonReload"]) {
                return Ok("no\n".to_owned());
            }
            Ok(String::new())
        })
        .unwrap();
        assert!(!refreshed);
        assert_eq!(fs_err::read_to_string(&dropin).unwrap(), future_hook);
        assert_eq!(
            calls,
            vec![format!("show -p NeedDaemonReload --value {DAEMON_UNIT}")]
        );

        // An absent drop-in is left untouched with zero systemctl calls.
        fs_err::remove_file(&dropin).unwrap();
        calls.clear();
        let refreshed = refresh_sweep_dropin_with(&dropin, DAEMON_UNIT, |args| {
            calls.push(args.join(" "));
            Ok(String::new())
        })
        .unwrap();
        assert!(!refreshed);
        assert!(!dropin.exists());
        assert!(calls.is_empty());
    }
}
